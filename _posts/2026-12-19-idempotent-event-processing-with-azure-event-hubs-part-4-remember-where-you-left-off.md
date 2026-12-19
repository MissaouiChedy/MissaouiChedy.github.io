---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs<br>Part 4 - Remember Where You Left Off"
date: 2026-12-19
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: /imgs/IdempotentEventProcessingPart4Cover.webp
---

<p class="summary">
Idempotent event processing with an ordering position: storing the last applied LSN alongside the entity state in Azure Table storage, guarding updates with conditional ETag writes, and the tradeoffs of trusting a producer-supplied position.
</p>

<div class="img-container">
  <img src="{{ site.url }}/imgs/IdempotentEventProcessingPart4Cover.webp" width="693" height="462" alt="Glowing amber orbs flowing along an elevated lane into a neon Las Vegas modernist pavilion with a stepped chevron gauge, while a red duplicate orb bounces off the entrance barrier" fetchpriority="high" />
</div>

In [Part 3]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.html), the business data acted as the deduplication record, thanks to a uniqueness constraint on inserts. That only works for events that create something. An update event on an existing entity has no new row for the table to reject.

In this post, you'll see how to deduplicate updates by storing an ordering position next to the state, in the same write. We cover where the position comes from, the conditional write that makes the check safe, and the cases where trusting the position loses data.

This is the third of four techniques. In the vocabulary of [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns), it uses *explicit deduplication*. For simplicity, the examples focus on one consumer's processing logic, and making non-transactional side effects safe is beyond the scope of this post.

<i class="fa fa-github" aria-hidden="true"></i> **Full working sample** [is available on Github as usual.](https://github.com/MissaouiChedy/BlogSamples/tree/main/AzureEventHubsIdempotentProcessing)



## Remember Where You Left Off
**Type:** explicit deduplication, with an ordering position stored in the business data.

You can think of the solution as a [checkpoint]({{ site.url }}/article/azure-event-hubs-checkpoints-and-rewinding.html#event-hubs-checkpoints) at the application level. The consumer checkpoint remembers a position per partition; here the business data remembers a **position per entity.** An event whose position is at or below the stored one was already applied.

The code in this section comes from the `IdempotencyTechnique3` project of the `AzureEventHubsIdempotentProcessing` sample.

The consumer handles `StockAdjustedEvent`, emitted by an inventory system. Each event carries a relative `Delta`: a restock adds units and a sale removes units. Applying one twice corrupts the stock, which makes this a good fit.

```csharp
public record StockAdjustedEvent(
    string Sku,
    int Delta,
    string Reason,
    long Lsn,
    DateTime AdjustedAt);
```

The console app runs a sender and a consumer concurrently on a 3-partition event hub with 1 day of retention. The consumer relies on two elements:

- **A checkpoint store:** a blob container, updated every n events per partition.
- **An inventory table:** the natural state of the consumer, in Azure Table storage. It holds the stock of each product, and the position of the last adjustment applied to it.

As in the [previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.html), there is no dedicated deduplication store.

## Where the Position Comes From

The `Lsn` field is the position. It is supplied by the producer, and it stands in for the log sequence number of a change in the source database. A typical source is [SQL Server change data capture (CDC)](https://learn.microsoft.com/en-us/sql/relational-databases/track-changes/about-change-data-capture-sql-server), where each captured change carries a `__$start_lsn` column.

The Event Hubs sequence number isn't a good fit here. As discussed in [Designing Data-Intensive Applications]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#designing-data-intensive-applications), a resent event gets a new sequence number, so the duplicate looks new. The `Lsn` is assigned at the source, before any send attempt, and a resend carries the same value.

In the sample, the `Lsn` is simulated with clock ticks:

```csharp
private long NextLsn()
{
    _lastLsn = Math.Max(_lastLsn + 1, DateTime.UtcNow.Ticks);
    return _lastLsn;
}
```

The sender also uses the `Sku` as the Event Hubs partition key. The adjustments of a given product land in the same partition, and are received in the order they were sent.

<div class="img-container">
  <img src="{{ site.url }}/imgs/BlogSamples-IdempotencyTechnique3LsnFlow.drawio.optimized.webp" width="917" height="482" alt="Three stock adjustment events for the same SKU flowing through one partition, with the resent event skipped because its Lsn is not greater than LastAppliedLsn" />
</div>

> With CDC, `__$start_lsn` is commit LSN, shared within a transaction, so a second change to the same row looks like a duplicate. Ordering also needs the position within the transaction. The [docs](https://learn.microsoft.com/en-us/sql/relational-databases/system-tables/cdc-capture-instance-ct-transact-sql) say to use `__$command_id`, not `__$seqval`, but `fn_cdc_get_all_changes` doesn't return `__$command_id`, and [in practice](https://learn.microsoft.com/en-us/answers/questions/1328359/how-to-accurately-sequence-change-data-capture-dat) people sort by `__$seqval`. Test it, or publish at most one change per entity per transaction (see [Tradeoffs of Trusting the Position](#tradeoffs-of-trusting-the-position)).

## The Position Is Stored With the State

The stored position lives in the same entity as the stock. Both change in the same write, so there is no failure window between applying an adjustment and recording it (no concurrency concerns).

```csharp
public class ProductStockEntity : ITableEntity
{
    public const string StockRowKey = "Stock";

    /*
     * The Sku
     */
    public string PartitionKey { get; set; } = default!;
    /*
     * Constant
     */
    public string RowKey { get; set; } = StockRowKey;
    public DateTimeOffset? Timestamp { get; set; }
    public ETag ETag { get; set; }

    public int QuantityOnHand { get; set; }

    /*
     * Any adjustment with a lower or equal
     * Lsn is considered already applied
     */
    public long LastAppliedLsn { get; set; }

    public DateTime LastAdjustedAt { get; set; }

    public void Apply(StockAdjustedEvent adjustment)
    {
        QuantityOnHand += adjustment.Delta;
        LastAppliedLsn = adjustment.Lsn;
        LastAdjustedAt = adjustment.AdjustedAt;
    }
}
```

The key design is the same as in [the previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-3-rely-on-natural-state.html#table-storage-key-design): the `Sku` is the Table storage partition key, and the row key is a constant.

## Check, Then Write Conditionally

The repository reads the product, compares the positions, and writes with the `ETag` it read. Consider a simplified version of the sample's `TryApplyAdjustmentAsync`:

```csharp
for (int attempt = 1; attempt <= MaxAttempts; attempt++)
{
    NullableResponse<ProductStockEntity> response = await tableClient
        .GetEntityIfExistsAsync<ProductStockEntity>(
            adjustment.Sku, ProductStockEntity.StockRowKey);

    ProductStockEntity? stock =
        response.HasValue ? response.Value : null;

    /*
     * The deduplication check: the stored Lsn
     * tells where the consumer is at for this product
     */
    if (stock is not null
        && adjustment.Lsn <= stock.LastAppliedLsn)
    {
        return new StockAdjustmentResult(false, ...);
    }

    try
    {
        if (stock is null)
        {
            stock = ProductStockEntity
                .FromFirstAdjustment(adjustment);

            /*
             * 409 Conflict if another writer
             * created the product in between
             */
            await tableClient.AddEntityAsync(stock);
        }
        else
        {
            stock.Apply(adjustment);

            /*
             * 412 Precondition Failed if another writer
             * updated the product since it was read
             */
            await tableClient.UpdateEntityAsync(
                stock, stock.ETag, TableUpdateMode.Replace);
        }

        return new StockAdjustmentResult(true, ...);
    }
    catch (RequestFailedException ex) when (IsConcurrentWrite(ex))
    {
        /*
         * Another writer won: loop to read again
         * and re-evaluate the Lsn
         */
    }
}
```

At runtime, the handler reaches one of these outcomes for every received event:

- **A new product:** the entity is inserted with the first adjustment.
- **A higher `Lsn`:** the `Delta` is applied and the new `Lsn` is stored in the same write.
- **An equal `Lsn`:** the event is a replay or a resend, so it is skipped and the stock is unchanged.
- **A lower `Lsn`:** the event is skipped as already applied. This case isn't always a duplicate, as discussed in [Tradeoffs of Trusting the Position](#tradeoffs-of-trusting-the-position).

The sample's graceful shutdown skips the final checkpoint on purpose. On the next run, the events handled since the last checkpoint are replayed, and their `Lsn` is found already applied.

> "No race" holds only because the check and the write behave as one atomic step. The `ETag` fails the write if the entity changed since it was read, and the loop then reads again and re-checks the `Lsn`. A plain read, check, then unconditional write is a [check-then-act](https://jakob.jenkov.com/tutorials/java-concurrency/race-conditions-and-critical-sections.html#check-then-act-critical-sections) race: two consumers can both pass the check and apply the same delta, corrupting the stock. This also answers the **fencing** point from the [first post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#designing-data-intensive-applications): a consumer that lost partition ownership fails its write, then finds the `Lsn` already applied. The sample runs a single consumer and never retries, so it doesn't demonstrate this; `MaxAttempts` bounds the retries.

## Tradeoffs of Trusting the Position

Like the previous technique, the **deduplication state is the business state.** On top of that, this technique works for update events, and has no TTL to size and no race to worry about (given the conditional write). The downsides all come from relying on the position:

- **The producer must supply a monotonic position.** The value must never go backwards, across runs and across producer restarts. In the sample, a clock moved back would break the simulation, and a counter restarting at 1 would make every new change look already applied.
- **The position can't detect gaps.** An `Lsn` is monotonic but not contiguous: it skips values. A check of `lsn > lastAppliedLsn` can't tell "the next change" from "a change is missing".
- **Out of order events lose data with deltas.** An older change that arrives after a newer one is skipped as already applied, and its delta is silently lost. The `o` key of the sample demonstrates it.
- **Partitioning by entity only helps up to a point.** Using the `Sku` as partition key keeps the events of a product ordered inside Event Hubs. It can't help when the producer publishes out of order, such as with concurrent publishers or a retry landing after a newer change.


## Closing Thoughts

Storing an ordering position next to the state extends the previous technique to update events: the position acts as an application-level checkpoint per entity, and a conditional write with the `ETag` keeps the check and the write atomic, even against a consumer that lost partition ownership.

The cost is trust in the producer's position, which must be monotonic. The common root of the gap and out of order downsides is the delta, since a skipped older event loses its change. The next post, [Part 5 - Use Declarative Events]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-5-use-declarative-events.html), changes what the event carries so that skipping one loses nothing.
