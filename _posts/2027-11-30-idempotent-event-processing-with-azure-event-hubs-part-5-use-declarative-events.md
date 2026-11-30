---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs<br>Part 5 - Use Declarative Events"
date: 2027-11-30
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: 
---

In [Part 4]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html), an ordering position stored with the state made update events idempotent. That position check has a flaw with deltas: an older event arriving after a newer one is skipped, and its change is silently lost.

In this post, the last of the series, you'll see how changing what the event carries removes that risk. A declarative event states the resulting state instead of the change, so skipping an older event loses nothing. We also compare the four techniques and look at other approaches.

In the vocabulary of [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns), this technique relies on *message semantics*. For simplicity, the examples focus on one consumer's processing logic, and making non-transactional side effects safe is beyond the scope of this post.

<!-- TODO: Confirm the sample URL once the AzureEventHubsIdempotentProcessing folder is pushed to the BlogSamples repository -->
<i class="fa fa-github" aria-hidden="true"></i> **Full working sample** [is available on Github as usual.](https://github.com/MissaouiChedy/BlogSamples/tree/main/AzureEventHubsIdempotentProcessing)



## Use Declarative Events
**Type:** message semantics, with an ordering position as a safeguard.

The previous technique skips events with an `Lsn` at or below the stored one. This works for duplicates, but the `Lsn` check turned out to be risky with deltas: a skipped older event loses its change. This technique removes that risk by changing what the event carries.

The code in this section comes from the `IdempotencyTechnique4` project of the `AzureEventHubsIdempotentProcessing` sample. It reuses the setup of the [previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html), so only the differences are covered here.

The consumer handles `StockLevelChangedEvent`, emitted by the same kind of inventory system. The consumer relies on two elements:

- **A checkpoint store:** a blob container, updated every 2 events per partition.
- **A stock levels table:** the natural state of the consumer, in Azure Table storage. It holds the stock of each product and the `Lsn` of the last change applied to it.

<div class="img-container">
  <img src="{{ site.url }}/imgs/BlogSamples-IdempotencyTechnique4Overview.drawio.optimized.webp" width="917" height="662" alt="Technique 4 setup: the sender publishes StockLevelChangedEvent events to a 3-partition event hub, the consumer replaces the stock in the stocklevels table when the Lsn is newer and skips the resent and out of order events, and checkpoints every 2 events per partition" />
</div>

### Event vs Message

In the [Enterprise Integration Patterns](https://www.enterpriseintegrationpatterns.com/patterns/messaging/EventMessage.html) vocabulary, an **event message** tells the receiver that something happened, while a [document message](https://www.enterpriseintegrationpatterns.com/patterns/messaging/DocumentMessage.html) transfers data for the receiver to use. A change event with a delta is mostly the first kind: it describes what happened and expects the receiver to replay it.

A **declarative event** leans towards the second kind. It states what the data *is* after the change, a style also known as [event-carried state transfer](https://martinfowler.com/articles/201701-event-driven.html). Compare the two events of the sample:

```csharp
/*
 * Technique 3: what happened (delta)
 */
public record StockAdjustedEvent(
    string Sku,
    int Delta,
    string Reason,
    long Lsn,
    DateTime AdjustedAt);

/*
 * Technique 4: what is (final state)
 */
public record StockLevelChangedEvent(
    string Sku,
    int QuantityOnHand,
    string Reason,
    long Lsn,
    DateTimeOffset ChangedAt);
```

The `Delta` becomes a `QuantityOnHand`. This is the "set the quantity to 5" form from [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns): applying it twice yields the same stock as applying it once. The `Reason` and `ChangedAt` fields are for information only.

### The Producer Owns the State

For this to work, the producer must know the resulting state. In the sample, the sender keeps the stock of each product (the source of truth), applies the change to it, then publishes the result:

```csharp
int quantityOnHand = Math.Max(0, _quantitiesOnHand[sku] + delta);
_quantitiesOnHand[sku] = quantityOnHand;

StockLevelChangedEvent change = new(
    sku,
    quantityOnHand,
    isRestock ? "Restock" : "Sale",
    NextLsn(),
    DateTimeOffset.UtcNow);
```

The `Lsn` comes from the same place as in the previous technique (a [source database position]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html#where-the-position-comes-from), simulated with clock ticks). The `Sku` is still the Event Hubs partition key, so the changes of a product are received in the order they were sent.

> For simplicity, the sender restarts every stock at 100 units on each run. The first change of a product in a run replaces whatever the consumer stored in an earlier run, since its `Lsn` is newer. This is expected with declarative events, the producer is the source of truth, but it makes the stock jump between runs.

### Replace the State

On the consumer side, the entity stores the final state instead of adjusting the stock:

```csharp
public void Apply(StockLevelChangedEvent change)
{
    /*
     * Replace, don't adjust
     */
    QuantityOnHand = change.QuantityOnHand;
    LastAppliedLsn = change.Lsn;
    LastChangedAt = change.ChangedAt;
}
```

The rest of the repository is the one from [the previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html#check-then-write-conditionally): read the product, skip the change when `Lsn <= LastAppliedLsn`, otherwise write conditionally with the `ETag` read, and retry up to `MaxAttempts` when another writer won. The `Lsn` and the stock still change in the same write.

What changes is the cost of a skipped event. At runtime, the handler reaches one of these outcomes:

- **A higher `Lsn`:** the stock is replaced with the state of the event.
- **An equal `Lsn`:** the event is a duplicate (a producer retry or a replay), so it is skipped.
- **A lower `Lsn`:** the event is stale, so it is skipped, **and nothing is lost.** The stored state is newer and already includes the change.

The last outcome is where declarative events pay off. The `o` key of the sample sends the newer change of a product first and the older one second. With deltas, the older delta was silently lost. Here, the consumer logs a stale change skipped, and the stock stays correct.

```csharp
else
{
    /*
     * Unlike with deltas, nothing is lost: the stored
     * state is newer and already includes this change
     */
    Console.WriteLine(
        $"RECEIVER: ==> Lsn {change.Lsn} < last applied "
        + $"{result.LastAppliedLsn} on {change.Sku}, "
        + $"stale change skipped ({result.QuantityOnHand} on hand)");
}
```

<div class="img-container">
  <img src="{{ site.url }}/imgs/BlogSamples-IdempotencyTechnique3vs4OutOfOrder.drawio.optimized.webp" width="917" height="489" alt="Out of order scenario for the same SKU, with deltas (technique 3) and declarative events (technique 4): with deltas the older change is skipped and its delta is lost, so the stock ends at 95 instead of 93; with declarative events the stock ends correct at 93" />
</div>

The inventory system starts at 100 units, sells 2 (Lsn 1001, stock 98) then 5 (Lsn 1002, stock 93), but publishes the newer change first. Both consumers skip the older event, since its Lsn is lower than 1002.

The outcome differs because of the payload. With deltas, the skipped -2 is lost, and the stock ends at 95 instead of 93. With declarative events, the newer state includes the older sale, so nothing is lost.

### Why Keep the Conditional Write

If skipping an older event is harmless, you might wonder whether the `ETag` conditional write is still needed. In my opinion it is, because of **fencing**, as discussed in [the previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html#check-then-write-conditionally).

Consider a consumer that lost partition ownership but is still processing an old event. Without the conditional write, it reads the product, passes the `Lsn` check, and overwrites a newer stock written meanwhile by the new owner. With the `ETag`, its write fails, and the retry finds the `Lsn` already applied.

The difference with deltas is how long the damage lasts:

- **With declarative events,** a wrong overwrite is **temporary.** The next change of the product replaces it with the right state.
- **With deltas,** the corruption is **permanent.** Nothing ever corrects the stock.

Declarative events make the failure cheaper, they don't make the check unnecessary: until the next change arrives, the stock is wrong, and a product that rarely changes can stay wrong for a long time.

### Tradeoffs of Declarative Events

The main advantage is that **skipping an event no longer loses information.** Gaps and out of order events are harmless, since the latest state is always complete. The technique also keeps the benefits of the previous one: no dedicated store, no TTL, and no window between the write and the record.

The downsides come in two groups. The first one is inherited from the previous technique, since the `Lsn` check is still there:

- **The producer must supply a monotonic `Lsn`,** across runs and producer restarts. A counter restarting at 1 makes every new change look stale.
- **The commit LSN caveat is worse.** With [SQL Server CDC](https://learn.microsoft.com/en-us/sql/relational-databases/system-tables/cdc-capture-instance-ct-transact-sql), two changes of a product in the same transaction share the same `__$start_lsn`. The second change, which carries the final state, is skipped as a duplicate, and the intermediate state stays until the next change. Declarative events don't repair this, since the skipped event was the newest one.
- **Each event costs a read and a conditional write.** On a hot product, concurrent writers can exhaust `MaxAttempts`.

The second group is specific to declarative events:

- **Intermediate transitions are invisible.** The consumer sees the stock go from 100 to 93, not the five sales in between. If it needs to react to every transition, such as one action per sale or an audit trail, this technique doesn't fit.
- **The producer must know and publish the full state,** consistent with the `Lsn` of the same commit. The event also grows with the size of the entity.
- **Deletes need tombstones.** A stale or replayed change after a hard delete recreates the entity, as with [natural state]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.html#tradeoffs-of-natural-state).

This technique fits consumers that **mirror the current state** of an entity, such as a read model or a cache, and where the producer can publish that state.


## Closing Thoughts

Declarative events make a skipped event harmless: the newer state already contains the older change, so duplicates, gaps and out of order delivery stop losing data. The cost moves to the producer, which must own and publish the full state with a monotonic position, and to the consumer, which no longer sees intermediate transitions.

The conditional write stays, since it protects the state from a consumer that lost partition ownership. Now that you've seen all four techniques, let's compare them and look at what remains.

### How the Techniques Compare

Each technique removes a limit of the previous one, and the last one builds on the position check of the third:

| Technique | Type | Event kind | Extra store | Main limit |
|---|---|---|---|---|
| [Remember what you processed]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-2-remember-what-you-processed.html) | Explicit deduplication | Any | Yes (a TTL store) | Failure window between the side effect and the record, TTL sizing |
| [Rely on natural state]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.html) | Explicit deduplication | Creation | No | Only events that create something; deleted entities can come back |
| [Remember where you left off]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html) | Explicit deduplication | Update with a delta | No | Needs a monotonic position; out of order events lose data |
| Use declarative events (this post) | Message semantics | Full state | No | The producer must publish the full state; intermediate transitions are invisible |

### Choosing a Technique

No technique is universal. The right one depends on the side effect, the events and what the producer can guarantee. These questions help narrow it down:

- **Does the side effect leave a trace in your own data?** If it doesn't (an email, an external API call), the first technique is the one that applies, with its failure window.
- **Does the event create something with a stable business identifier?** The second technique is the simplest option: the insert is the check.
- **Does the event update existing state, and can the producer supply a monotonic position?** The third technique fits, as long as events can't arrive out of order, or losing a skipped one is acceptable.
- **Does the consumer mirror the current state of an entity, and can the producer publish it?** The fourth technique is the most forgiving: duplicates, gaps and reordering all converge to the right state.

### What Remains Out of Scope

The examples in this series assume the processing logic is transactional with the state it updates. Non-transactional side effects, such as sending an email or calling an external API, can't share a transaction with the state. They need more care than shown here, and the first technique only narrows the failure window, it doesn't close it.

### Other Approaches

More techniques exist, and are worth further reading. I haven't covered them in this series:

- **Ideas from CRDTs (conflict-free replicated data types):** data structures whose merge operation tolerates duplicates and reordering by design, and converge to the same state. Declarative events with a position share part of that spirit.
- **Leaning on the messaging system:** relying on guarantees provided by the platform, such as the ordering of events within a partition, to simplify what the consumer has to defend against.
- **Pure computation:** when the processing is a pure function of the event, with a deterministic output key, handling an event twice overwrites the same result with itself.
- **Kafka transactions:** currently in public preview in the Premium and Dedicated tiers of Event Hubs, they let a consumer atomically commit its offsets together with the events it produces.
- **Preventing duplicates at the source:** reducing the duplicates that reach the consumer in the first place, with the options below.
- **Idempotent publishing in the Event Hubs SDK:** the buffered producer has an `EnableIdempotentRetries` option, which prevents the SDK's own retries from creating duplicates.
- **The Kafka idempotent producer (`enable.idempotence=true`):** the equivalent for clients using the Kafka endpoint.
- **Broker-side duplicate detection windows, as in Azure Service Bus:** the broker discards a message whose identifier was already seen during a configured time window.

Preventing duplicates at the source lowers their volume, but it doesn't remove the need for an idempotent consumer. Duplicates can still appear while receiving, for example after a crash or a partition rebalance, as discussed in [the first post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-receiving).
