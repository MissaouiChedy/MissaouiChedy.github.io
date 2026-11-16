---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs<br>Part 2"
date: 2026-12-16
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: 
---

In the [previous post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html), I discussed why Azure Event Hubs consumers should be idempotent: duplicates can appear [while sending]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-sending) and [while receiving]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-receiving), and checkpointing alone can't remove them.

I also reviewed the [theory and the state of the art]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#idempotent-processing-theory-and-state-of-the-art) on the subject.

In this post, I would like to share concrete techniques that have been useful to me for implementing idempotent event processing.

## Techniques for implementing idempotency

The goal of this section is to share techniques that have been useful to me, and it is **not a complete catalog.** Some additional approaches are listed in the [closing thoughts](#closing-thoughts).

Each technique's description will include the following:

- **Type:** whether it belongs to the *explicit deduplication* or to the *message semantics* category of the [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns) discussion.
- **Tradeoffs:** the pros and cons, demonstrated rather than only stated.

The techniques are ordered from the most generic to the most domain specific. The dedicated store of the first technique gives way to business data, then to ordering metadata, and finally to events that need no deduplication state.

For simplicity, the examples focus on one consumer's processing logic. Making non-transactional side effects, such as calling an external system, safe is beyond the scope of this post.

### 1. Remember What You Processed

**Type:** explicit deduplication.

The first technique is the most generic one: the consumer keeps a record of the events it already handled, and skips an event when its identifier is in that record. It doesn't depend on any business data, which makes it usable when the side effect has **no natural state** to inspect.

The code in this section comes from the `IdempotencyTechnique1` project of the `AzureEventHubsIdempotentProcessing` sample.

In the sample, the consumer handles `OrderPlaced` events and sends an order confirmation email for each one. This is a good fit for the technique because an email can't be queried afterwards ("was this email already sent?") and can't share a transaction with anything else.

```csharp
public record OrderPlaced(string OrderId, string CustomerEmail, decimal Total, DateTime PlacedAt);
```

The `IdempotencyTechnique1` console app runs a sender and a consumer concurrently, on a 3-partition event hub with 1 day of retention. The consumer relies on three elements:

- **A checkpoint store:** a blob container, updated every 2 events per partition to make replays easy to trigger.
- **A processed events store:** an Azure Managed Redis instance holding the identifiers of processed events.
- **A fake email sender:** prints a line to the console, standing in for an email provider.

The deduplication key is the [`MessageId`](https://learn.microsoft.com/en-us/dotnet/api/azure.messaging.eventhubs.eventdata.messageid?view=azure-dotnet) of the event. It is set by the producer, **once per logical event and before sending.**

```csharp
EventData eventData = new(BinaryData.FromObjectAsJson(order))
{
    // Assigned once per logical event, so that SDK send retries carry the same value
    MessageId = Guid.NewGuid().ToString()
};

await eventHubProducerClient.SendAsync([eventData], new SendEventOptions { PartitionKey = order.OrderId });
```

This ordering matters. As discussed in [Duplicates While Sending]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-sending), a retried send creates a second event with its own offset and sequence number. Only a value assigned by the producer before the first attempt can tell the consumer that both events represent the same business fact.

To reproduce this, the sample can resend an already sent order with the same body and the same `MessageId`. This is what a producer retry after a lost acknowledgment looks like from the consumer side.

The responsibility of the `ProcessedEventsStore` is to answer one question ("did I see this `MessageId`?") and to record new ones. Each identifier becomes a Redis key with a TTL.

```csharp
public async Task<bool> IsProcessedAsync(string messageId)
{
    return await _cache.KeyExistsAsync(GetProcessedEventKey(messageId));
}

public async Task<bool> MarkAsProcessedAsync(string messageId)
{
    return await _cache.StringSetAsync(
        GetProcessedEventKey(messageId),
        DateTime.UtcNow.ToString("o"),
        _processedEventTtl,   // the key expires on its own
        When.NotExists);      // SET NX: only the first writer succeeds
}

private string GetProcessedEventKey(string messageId)
{
    return $"{EventhubNamespace}|{Eventhub}|{ConsumerGroup}|processed|{messageId}";
}
```

Two details are worth noting:

- **The key is scoped by consumer group.** Each consumer group is an independent reader of the event hub, so a `MessageId` processed by one group must not make another group skip the event.
- **`SET NX` is atomic.** When two consumers record the same `MessageId` concurrently, only one of them gets `true` back. The sample doesn't use the return value, but it is available when you need to know who recorded first.

At runtime, the handler runs the same sequence for every received event. Consider the following simplified version of the sample's `ProcessEventHandler`:

```csharp
string? messageId = eventArgs.Data.MessageId;

if (await _processedEventsStore.IsProcessedAsync(messageId))
{
    Console.WriteLine("RECEIVER: ==> Already processed, skipped");
}
else
{
    OrderPlaced order = eventArgs.Data.EventBody.ToObjectFromJson<OrderPlaced>()!;

    await _emailSender.SendOrderConfirmationAsync(order);

    // Failure window: a crash here sends a duplicate email on replay
    await _processedEventsStore.MarkAsProcessedAsync(messageId);
}

await CheckpointIfThresholdReachedAsync(eventArgs, partitionId);
```

The order of operations is the core of the technique: check, perform the side effect, record the identifier, and only then let the checkpoint logic run. A skipped event is still counted towards the checkpoint, otherwise a partition made of duplicates would never advance.

For brevity, the sample logs failed events instead of retrying them, and assumes every event carries a `MessageId`. A production consumer would need to decide what to do with events that don't.

The main advantage is that **no natural state is required.** Any handler can be wrapped this way, including ones whose side effect is opaque, such as sending an email or calling an external API.

The downsides are more numerous, and they explain why the next techniques exist:

- **The two stores can't be updated in the same transaction.** The email provider and Redis don't share a transaction, so the write order is a choice. Recording the identifier **after** the side effect (as the sample does) risks a duplicate email if the process crashes in between. Recording it **before** risks losing the email: the replay is skipped while the email was never sent. As discussed in [Does Checkpointing At Every Event Solve This?]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#does-checkpointing-at-every-event-solve-this), I would prefer duplicates over losses here.
- **Concurrent duplicates still have a window.** The `IsProcessedAsync` check and the side effect aren't atomic. Handlers of a given partition run sequentially, but when partition ownership changes, two consumers can both pass the check before either one records the identifier. `SET NX` keeps the record consistent, it doesn't stop the second email.
- **The TTL must exceed the worst-case replay window.** If an identifier expires and the event is replayed afterwards, the duplicate goes through. In the sample, consumers can't rewind further than the event hub retention (1 day), so a 25 hours TTL covers any replay. A longer retention requires a longer TTL, and a larger store.
- **Durability is on you.** The sample uses a single Azure Managed Redis node without high availability and with the `VolatileTTL` eviction policy, which evicts keys with the shortest TTL under memory pressure. A failover, a restart or an eviction silently forgets identifiers, and the corresponding duplicates are processed again. Treat the store as part of the correctness of your system, not as a disposable cache.
- **It adds a dependency and a round trip per event.** Each event costs at least one read, and one write for new events, on a store that must be available for the consumer to make progress.

The next technique removes the dedicated store by relying on the state the business already keeps.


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
