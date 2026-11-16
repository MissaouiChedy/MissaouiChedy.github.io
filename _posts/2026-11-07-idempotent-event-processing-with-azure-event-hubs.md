---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs"
date: 2026-11-07
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: 
---

When you consume events from Azure Event Hubs, the same event can reach your handlers more than once. 

This means most consumer processing logic should be **idempotent:** handling an event a second time should leave the system in the same state as handling it once. 

Idempotency here is a property of the processing logic you write, and not necessarily a feature of Azure Event Hubs.

In this post, I would like to share some techniques that have been useful to me for implementing idempotent event processing.

## Why Idempotency ?

Event Hubs consumers typically get an [**at-least-once** event delivery guarantee:](https://learn.microsoft.com/en-us/azure/architecture/serverless/event-hubs-functions/resilient-design#idempotency) an event can be delivered and processed one or more times, you shouldn't expect exactly once.

Duplicates can appear at two points of the pipeline: when sending and when receiving.

### Duplicates While Sending

A producer that doesn't receive an acknowledgment can't tell whether the service stored the event. Typically, **[the SDK retry policy](https://learn.microsoft.com/en-us/dotnet/api/azure.messaging.eventhubs.producer.eventhubproducerclientoptions.retryoptions?view=azure-dotnet) sends it again.** If the first attempt did succeed and only the acknowledgment was lost, the event hub now holds two copies.

At runtime, the two copies are separate events with their own offsets and sequence numbers. The consumer has no built-in way to know they represent the same business fact and should **rely on application specific keys** to determine uniqueness. 

### Duplicates While Receiving

As discussed in the [Azure Event Hubs Checkpoints & Rewinding]({{ site.url }}/article/azure-event-hubs-checkpoints-and-rewinding.html) post, consumers track progress with a **checkpoint** stored in a checkpoint store. A new owner of a partition resumes from the last checkpoint (see also [Balance partition load across multiple instances](https://learn.microsoft.com/en-us/azure/event-hubs/event-processor-balance-partition-load)).

We also discussed why [checkpointing at every event is not a good idea]({{ site.url }}/article/azure-event-hubs-checkpoints-and-rewinding.html#checkpoint-cost--best-practices): each update has a cost, so checkpoints are typically batched.

The consequence is that there is room for events processed but not checkpointed thus eventually reprocessed. 

<div class="img-container">
  <img src="{{ site.url }}/imgs/IdempotencyReprocessing.optimized.webp" width="522" height="201" alt="Idempotency Reprocessing" />
</div>

Common situations include:

- **Batched or interval checkpoints:** checkpointing every N events or every few seconds is cheaper, but widens the window of events that get replayed after a failure.
- **No checkpoint on exit:** if the processor stops without writing a final checkpoint, the events handled since the last one are replayed on restart.
- **Crash:** the process dies between handling an event and checkpointing it.
- **Partition ownership changes:** when instances join or leave (during auto-scale for example), partitions are rebalanced. The new owner starts from the last checkpoint, while the previous owner may still have been working on events past it.

### Checkpointing At Every Event Solves This ?

Checkpointing after each event narrows the replay window at a cost but doesn't close it. A crash can still occur in the event handler before the checkpoint operation.

At runtime, the sequence looks like this:

1. The handler performs an operation.
2. The process crashes before `UpdateCheckpointAsync` completes.
3. The next owner resumes from the previous checkpoint and handles the same event again.

One might think about **checkpointing before handling the event,** this ensures that duplicates are eliminated but introduces a bigger risk of missing events.

For most workloads, I would prefer duplicates over losses, and then make the handler tolerate them.

## Idempotent Processing Theory and State of The Art

Idempotency is a widely discussed (dare I say classic?) subject in computer science and software engineering. Before looking at concrete techniques, let's look at some reference sources that discuss the matter.

The term comes from mathematics, where an idempotent function produces the same result when applied to its own output: `f(x) = f(f(x))`. In messaging, this translates into a message that has the same effect whether the receiver handles it once or several times.

The following are the resources I found most useful, from the general pattern to the Azure specific guidance.

### Enterprise Integration Patterns

[Enterprise Integration Patterns](https://martinfowler.com/books/eip.html) (EIP) is a classic messaging book. It describes the [Idempotent Receiver](https://www.enterpriseintegrationpatterns.com/patterns/messaging/IdempotentReceiver.html) pattern, which starts from an observation: even when a sender sends a message once, the receiver may receive it more than once.

The proposed solution is to design a receiver that can safely receive the same message multiple times. EIP identifies two primary means:

1. **Explicit deduplication:** remove duplicate messages, typically by remembering which ones were already handled.
2. **Message semantics:** define messages so that applying them again is harmless, for example "set the quantity to 5" instead of "add 1 to the quantity".

Each example in the [techniques section](#techniques-for-implementing-idempotency) of this post indicates which of these two categories it belongs to. The pattern is also related to [Guaranteed Delivery](https://www.enterpriseintegrationpatterns.com/patterns/messaging/GuaranteedMessaging.html): a messaging system that persists messages to avoid losing them will, in some failure cases, deliver them again.

### Azure Architecture Center and Azure Functions

The [Idempotent Consumer pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/idempotent-consumer) in the Azure Architecture Center is the same idea applied to brokers such as Event Hubs, Service Bus, Kafka and RabbitMQ. It states that exactly-once delivery is impractical across a distributed system, and that at-least-once delivery combined with a consumer that ignores duplicates gives **effectively-once** processing.

It also turns the deduplication option into an operational checklist:

- Choose a **stable deduplication key** that survives redelivery, such as a producer-assigned message identifier or a business-level idempotency key.
- Decide where to store processed keys: a dedicated table (sometimes called an *inbox*) or the business entity itself.
- Commit the key and the side effects in **the same transaction**, otherwise a crash between the two leaves a failure window.
- Guard against concurrent duplicates with a **uniqueness constraint**, since a check-then-process flow can race when competing consumers receive the same message.

Two other Microsoft Learn articles complement it:

- [Designing Azure Functions for identical input](https://learn.microsoft.com/en-us/azure/azure-functions/functions-idempotent) lists defensive behaviors such as verifying that data exists before a delete, checking that it doesn't exist before a create, concurrency controls and data freshness validation. Most of these are semantic techniques in EIP terms.
- [Resilient Azure Event Hubs and Azure Functions design](https://learn.microsoft.com/en-us/azure/architecture/serverless/event-hubs-functions/resilient-design#idempotency) discusses idempotency specifically in the Event Hubs context, which is the same guidance linked earlier in this post.

### Designing Data-Intensive Applications

[Designing Data-Intensive Applications](https://www.oreilly.com/library/view/designing-data-intensive-applications/9781491903063/) by Martin Kleppmann covers the design of data systems in general. Its chapter on stream processing asks a question that applies directly to Event Hubs consumers: if processing can be repeated after a failure, how do you get the effect of processing each event exactly once?

The answer I found most practical is **idempotence**: repeating an operation has the same effect as running it once, so a retry is harmless. Extra metadata can turn an operation that isn't naturally idempotent into one that is.

> The chapter also discusses **atomic commit protocol**, where the output of processing and the acknowledgment of the input (such as the offset) succeed or fail together in one transaction. In my opinion, it is **more about implementing transactions** across systems than about making processing repeatable.

In practice, this metadata is a marker stored with the state, written in the same atomic operation as the state change. Two kinds of markers are useful with Event Hubs:

- **A position:** the [sequence number](https://learn.microsoft.com/en-us/dotnet/api/azure.messaging.eventhubs.eventdata.sequencenumber?view=azure-dotnet) assigned by Event Hubs when the event was enqueued in a partition. It tells you whether this event is newer than the last one applied.
- **An application specific key:** an identifier set by the producer, such as [`EventData.MessageId`](https://learn.microsoft.com/en-us/dotnet/api/azure.messaging.eventhubs.eventdata.messageid?view=azure-dotnet), that uniquely identifies the logical event. It tells you whether this event was already applied.

*The position* works well when events are processed in order: a replayed event carries a sequence number lower than or equal to the stored one and is ignored. It only makes sense within an ordered stream, and Event Hubs orders events per partition, not across the event hub.

*The application specific key* covers what the position can't. As discussed in [Duplicates While Sending](#duplicates-while-sending), a producer retry creates a second event with its own sequence number, so the position looks new. The consumer instead records the keys it already processed, ideally in the same transaction as the side effect.

Kleppmann also notes that idempotence may require [**fencing**](https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html#making-the-lock-safe-with-fencing) when a partition moves from one node to another, so that the previous owner can't keep applying updates. In Event Hubs terms, this maps to the [partition ownership changes](#duplicates-while-receiving) discussed earlier.

The conclusion matches the Azure Architecture Center guidance: idempotent processing on top of at-least-once delivery achieves exactly-once *effects* with a small overhead. The delivery stays at-least-once; only the observable outcome becomes exactly-once.

### Additional Resources
For a more theoretical angle, Pat Helland's [Idempotence Is Not a Medical Condition](https://doi.org/10.1145/2160718.2160734) (ACM Queue) discusses why at-least-once messaging pushes the responsibility of handling duplicates to the application.

## Techniques for implementing idempotency

- The objective of this post is to share some techniques that I found useful rather than providing a complete view
- Pros and Cons for each
- Mention if dedup or semantic for each
- Demonstrate pros and cons for each
- Techniques transition from: dedup + specific state -> dedup + natural state -> semantic

### 1. Remember What You Processed
- Type: Deduplication
- Store Event Ids (unique ids generated by the producer, such as a GUID set in `MessageId`) in a separate in-memory database with a TTL
- Pro: usable when no natural state is available
- MessageId set by producer
- Con: the dedup store and the business store can't be updated in the same transaction. Recording the id after the side effect risks reprocessing on a crash in between; recording it before risks losing the event. The write order is a choice to discuss
- Con: the TTL must exceed the worst-case replay window (long outage, manual rewind), otherwise ids expire and duplicates go through
- Con: Durability
- Ids generated by SDK: `eventArgs.Data.MessageId`


### 2. Rely on Natural State
- Type: Deduplication
- Now we start relying on business specific details
- Rely on app specific Ids
- Relying on natural state + availability of natural state store removes the need for dedicated dedup state.
- Duplicate key violation is OK and expected
  - or can verify directly in natural state
- The business id is the deduplication key: a uniqueness constraint (primary key) rejects concurrent duplicates, and the key is written in the same transaction as the state change, closing the failure window (ties back to the Azure Architecture Center checklist)

- Con: only works for events that create something. For an update event such as `OrderShipped` on an existing order, the order id is already stored, so the uniqueness constraint can't tell the first application from the second
- Con: deleted entities can come back. If an entity is created, then hard deleted, and a replayed creation event arrives afterwards, the row is recreated since nothing remembers it existed. Soft deletes or tombstones prevent this at the cost of retaining data
- Con: each duplicate costs a failed write. Exception driven handling gets noisy during a large replay, and a rejected write still consumes resources (a `409 Conflict` in Cosmos DB still consumes RUs). In SQL, `INSERT ... ON CONFLICT DO NOTHING` or `MERGE` avoids the exception

### 3. Remember Where you are at (Application Specific)
- Type: Deduplication
- Rely on app specific sequence (CDC change LSN)
- In addition, to checkpoint application can track timestamp and an ordering lsn per entity
- pro: no TTL, no race
- As mentioned previously, sequence number can hide duplicate messages (duplicates during sending) but lsn carries stronger uniquness info
- Answers the fencing point
- Cons: producer should supply monotonic ordering
- Cons: Rely on Ordering
- Cons: Events should be about 1 event


### 4. Leverage Declarative Events
- Event vs Message
- Design events to be declarative
  - Final state and not delta
- 
- Con: a replay temporarily rolls the state back to older values before converging again, and readers or downstream consumers can observe that intermediate state => Mention that a combination of this and staleness detection can be a solution
- Cons: Rely on Ordering

## Closing Thoughts

- Combining techniques 3 and 4 is the most impactful
- More techniques exist
- TODO: state that non-transactional side effects (sending an email, calling an external API) are out of scope for these techniques
- References for more techniques:
    - Ideas from CRDTs
    - Leaning on the messaging system
    - Pure computation
    - Kafka Transactions is currently in public preview in the Premium and Dedicated tiers.
    - Prevent duplicates at the source
    - Idempotent publishing in the Event Hubs SDK. The buffered producer has an EnableIdempotentRetries option. 
    - Kafka idempotent producer (enable.idempotence=true) on the Kafka endpoint.
    - Broker-side duplicate detection windows, as in Azure Service Bus.
    