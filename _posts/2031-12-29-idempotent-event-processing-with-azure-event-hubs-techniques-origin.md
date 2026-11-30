---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs Techniques Origin"
date: 2031-12-29
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: 
---

In the [previous post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html), we discussed why Azure Event Hubs consumers should be idempotent: duplicates can appear [while sending]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-sending) and [while receiving]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-receiving), and checkpointing alone can't remove them. We also reviewed the [theory and the state of the art]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#idempotent-processing-theory-and-state-of-the-art).

In this post, I'll walk through four techniques I've found useful for implementing idempotent event processing. They're ordered from most generic to most domain-specific: from a dedicated store to business data, then to ordering metadata, and finally to events that carry the full state, so that skipping one loses nothing.

For each technique, you'll see whether it uses *explicit deduplication* or relies on *message semantics*, as discussed in [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns). The examples show the tradeoffs, and the [closing thoughts](#closing-thoughts) point to other approaches.

For simplicity, the examples focus on one consumer's processing logic. Making non-transactional side effects, such as calling an external system, safe is beyond the scope of this post.

<!-- TODO: Confirm the sample URL once the AzureEventHubsIdempotentProcessing folder is pushed to the BlogSamples repository -->
<i class="fa fa-github" aria-hidden="true"></i> **Full working sample** [is available on Github as usual.](https://github.com/MissaouiChedy/BlogSamples/tree/main/AzureEventHubsIdempotentProcessing)



## Remember What You Processed

**Type:** explicit deduplication.

The first technique is the most generic one: the consumer keeps a record of the events it already handled, and skips an event when its identifier is in that record. It doesn't depend on any business data, which makes it usable when the side effect has **no natural state** to inspect.

The code in this section comes from the `IdempotencyTechnique1` project of the `AzureEventHubsIdempotentProcessing` sample.

In the sample, the consumer handles `OrderPlaced` events and sends an order confirmation email for each one. This is a good fit for the technique because an email can't be queried afterwards ("was this email already sent?") and can't share a transaction with anything else.

```csharp
public record OrderPlaced(
    string OrderId,
    string CustomerEmail,
    decimal Total,
    DateTime PlacedAt);
```

The `IdempotencyTechnique1` console app runs a sender and a consumer concurrently, on a 3-partition event hub with 1 day of retention. The consumer relies on three elements:

- **A checkpoint store:** a blob container, updated every 2 events per partition to make replays easy to trigger.
- **A processed events store:** an Azure Managed Redis instance holding the identifiers of processed events.
- **A fake email sender:** prints a line to the console, standing in for an email provider.

The deduplication key is the [`MessageId`](https://learn.microsoft.com/en-us/dotnet/api/azure.messaging.eventhubs.eventdata.messageid?view=azure-dotnet) of the event. It is set by the producer, **once per logical event and before sending.**

```csharp
EventData eventData = new(BinaryData.FromObjectAsJson(order))
{
    /*
     * Assigned once per logical event,
     * so that SDK send retries carry
     * the same value
     */
    MessageId = Guid.NewGuid().ToString()
};

await eventHubProducerClient.SendAsync(
    [eventData],
    new SendEventOptions { PartitionKey = order.OrderId });
```

This ordering matters. As discussed in [Duplicates While Sending]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#duplicates-while-sending), a retried send creates a second event with its own offset and sequence number. Only a value assigned by the producer before the first attempt can tell the consumer that both events represent the same business fact.

To reproduce this, the sample can resend an already sent order with the same body and the same `MessageId`. This is what a producer retry after a lost acknowledgment looks like from the consumer side.

The responsibility of the `ProcessedEventsStore` is to answer one question ("did I see this `MessageId`?") and to record new ones. Each identifier becomes a Redis key with a TTL.

```csharp
public async Task<bool> IsProcessedAsync(string messageId)
{
    /*
     * EXPIRE only succeeds on an existing
     * key: checks and restarts the TTL
     * in one atomic command
     */
    return await _cache.KeyExpireAsync(
        GetProcessedEventKey(messageId),
        _processedEventTtl);
}

public async Task<bool> MarkAsProcessedAsync(string messageId)
{
    return await _cache.StringSetAsync(
        GetProcessedEventKey(messageId),
        DateTime.UtcNow.ToString("o"),
        /*
         * The key expires on its own
         */
        _processedEventTtl,
        /*
         * SET NX: the first record
         * is kept
         */
        When.NotExists);
}

private string GetProcessedEventKey(string messageId)
{
    return $"{EventhubNamespace}|{Eventhub}|{ConsumerGroup}"
        + $"|processed|{messageId}";
}
```

Three details are worth noting:

- **The key is scoped by consumer group.** Each consumer group is an independent reader of the event hub, so a `MessageId` processed by one group must not make another group skip the event.
- **A skipped duplicate restarts the TTL.** A resent event is retained by the event hub from its own enqueue time, not from the original's. Without the refresh, a duplicate enqueued 20 hours after the original, and replayed 6 hours later, would find the key expired. `KeyExpireAsync` only succeeds on an existing key, so the check and the refresh are a single atomic command.
- **`SET NX` keeps the first record, it doesn't prevent concurrent duplicates.** When two consumers record the same `MessageId`, only one of them gets `true` back, but by then both have already sent the email (see the [tradeoffs](#tradeoffs-of-a-dedicated-store)). The sample doesn't use the return value.

At runtime, the handler runs the same sequence for every received event. Consider the following simplified version of the sample's `ProcessEventHandler`:

```csharp
string? messageId = eventArgs.Data.MessageId;

if (await _processedEventsStore.IsProcessedAsync(messageId))
{
    Console.WriteLine("RECEIVER: ==> Already processed, skipped");
}
else
{
    OrderPlaced order = eventArgs.Data.EventBody
        .ToObjectFromJson<OrderPlaced>()!;

    await _emailSender.SendOrderConfirmationAsync(order);

    /*
     * Failure window: a crash here
     * sends a duplicate email on
     * replay
     */
    await _processedEventsStore.MarkAsProcessedAsync(messageId);
}

await CheckpointIfThresholdReachedAsync(eventArgs, partitionId);
```

The order of operations is the core of the technique: check, perform the side effect, record the identifier, and only then let the checkpoint logic run. A skipped event is still counted towards the checkpoint, otherwise a partition made of duplicates would never advance.

For brevity, the sample logs failed events instead of retrying them, and assumes every event carries a `MessageId`. A production consumer would need to decide what to do with events that don't.

The main advantage is that **no natural state is required.** Any handler can be wrapped this way, including ones whose side effect is opaque, such as sending an email or calling an external API.

### Tradeoffs of a Dedicated Store

The downsides are more numerous, and they explain why the next techniques exist:

- **The two stores can't be updated in the same transaction.** The email provider and Redis don't share a transaction, so the write order is a choice. Recording the identifier **after** the side effect (as the sample does) risks a duplicate email if the process crashes in between. Recording it **before** risks losing the email: the replay is skipped while the email was never sent. As discussed in [Does Checkpointing At Every Event Solve This?]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#does-checkpointing-at-every-event-solve-this), I would prefer duplicates over losses here.
- **Concurrent duplicates still have a window.** The `IsProcessedAsync` check and the side effect aren't atomic. Handlers of a given partition run sequentially, but when partition ownership changes, two consumers can both pass the check before either one records the identifier. `SET NX` keeps the record consistent, it doesn't stop the second email.
- **The TTL must exceed the worst-case duplicate window.** If an identifier expires and a duplicate arrives afterwards, the duplicate goes through. The window has two parts: replays, which can't reach further back than the event hub retention (1 day), and producer retries, which can resend an event long after the original. Restarting the TTL on each skipped duplicate covers the replays of a resent event, but not a retry that first arrives after the key expired. In the sample the producer resends within a run, so a 25 hours TTL covers both. A longer retention or a longer producer retry window requires a longer TTL, and a larger store.
- **Durability is on you.** The sample uses a single Azure Managed Redis node without high availability and with the `VolatileTTL` eviction policy, which evicts keys with the shortest TTL under memory pressure. A failover, a restart or an eviction silently forgets identifiers, and the corresponding duplicates are processed again. Treat the store as part of the correctness of your system, not as a disposable cache.
- **It adds a dependency and a round trip per event.** Each event costs at least one read, and one write for new events, on a store that must be available for the consumer to make progress.

The next technique removes the dedicated store by relying on the state the business already keeps.


## Rely on Natural State
**Type:** explicit deduplication, with the business data as the record.

Most consumers already persist something about the events they handle: an order, a payment, a customer profile. That **natural state** can answer "did I already process this event?" when it is keyed by an identifier the event carries.

Here we start relying on business specific details. The deduplication key is an application specific identifier in the event body, such as an order id, instead of event metadata such as `MessageId`. It is stable across producer retries, since it was assigned when the order was placed.

The code in this section comes from the `IdempotencyTechnique2` project of the same sample.

The consumer handles the same kind of `OrderPlacedEvent`, but its side effect is different: it stores each order in an Azure Table storage table named `orders`. Storing the order is the only side effect, and the stored order is the record of what was processed.

```csharp
public record OrderPlacedEvent(
    string OrderId,
    string CustomerEmail,
    decimal Total,
    DateTime PlacedAt);
```

The console app has the same shape as in the first technique: a sender and a consumer running concurrently on a 3-partition event hub with 1 day of retention. The consumer relies on two elements:

- **A checkpoint store:** a blob container, updated every 2 events per partition.
- **An orders table:** the natural state of the consumer, hosted in a storage account.

There is no processed events store. This removes a dependency, a round trip per event and a TTL to reason about. The natural state store must be available for the consumer to make progress, which is already the case, since the consumer can't do its job without it.

### Where the Deduplication Key Comes From

Unlike the first technique, the sender doesn't assign a `MessageId`. The `OrderId` of the event body is the deduplication key, and it is assigned by the business logic once, when the order is placed.

```csharp
string[] guidBlocks = Guid.NewGuid().ToString().Split('-');

OrderPlacedEvent order = new(
    /*
     * Two GUID blocks (48 random bits):
     * short, with an unlikely collision
     * in the persistent orders table
     */
    $"ORD-{guidBlocks[0]}-{guidBlocks[1]}",
    ...);
```

The identifier generation above is only an illustrative example. In practice, collisions can occur with it: two different orders sharing an `OrderId` would make the second one look like a duplicate and be silently dropped.

In a production scenario, use something strongly unique, such as a full GUID or an identifier coming from your domain (an order number, a payment reference).

The sender also uses the `OrderId` as the Event Hubs partition key. A resent order therefore lands in the same Event Hubs partition as the original, and a given partition's handlers run sequentially.

### The Insert Is the Check

In the first technique, the handler checked the processed events store, performed the side effect, then recorded the identifier. Here the order is stored with a single insert, and the table enforces uniqueness. Consider the repository:

```csharp
public async Task<bool> TryCreateOrderAsync(
    OrderPlacedEvent orderEvent)
{
    try
    {
        var orderEntity = OrderEntity.FromOrderEvent(orderEvent);
        await tableClient.AddEntityAsync(orderEntity);
        return true;
    }
    catch (RequestFailedException ex)
        when (ex.Status == 409
            && ex.ErrorCode == TableErrorCode.EntityAlreadyExists)
    {
        /*
         * A duplicate key violation is
         * expected: the order was
         * already processed
         */
        return false;
    }
}
```

A `409 Conflict` isn't an error condition here, it is the deduplication signal. The handler treats it as "already processed" and moves on to the checkpoint logic, as a skipped event still counts towards the checkpoint:

```csharp
OrderPlacedEvent order = eventArgs.Data.EventBody
    .ToObjectFromJson<OrderPlacedEvent>()!;

/*
 * No check before the write: the insert
 * is the check, and it is atomic
 */
if (await _orderRepository.TryCreateOrderAsync(order))
{
    Console.WriteLine(
        $"RECEIVER: ==> Order {order.OrderId} "
        + $"stored for {order.CustomerEmail}");
}
else
{
    Console.WriteLine(
        $"RECEIVER: ==> Order {order.OrderId} "
        + "already stored, skipped");
}

await CheckpointIfThresholdReachedAsync(eventArgs, partitionId);
```

A variation of the previous is to verify directly in the natural state, with a point lookup such as `GetEntityIfExistsAsync`, and skip the insert when the order exists. This avoids a rejected write, but it is a [check-then-act](https://jakob.jenkov.com/tutorials/java-concurrency/race-conditions-and-critical-sections.html#check-then-act-critical-sections) sequence that can cause a race condition.

This design maps to the checklist from the [Azure Architecture Center]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#azure-architecture-center-and-azure-functions) discussed in the previous post:

- **Stable deduplication key:** the business `OrderId`, which survives redelivery.
- **Key and state in the same operation:** the key is part of the stored entity, so there is no failure window between processing an event and recording it.
- **Uniqueness constraint:** the table rejects a concurrent insert of the same order, so two consumers racing on the same event can't both succeed. The sample runs a single consumer and doesn't demonstrate this case.

At runtime, a replayed or resent event goes through the same path: the insert is rejected, the handler logs a skip, and the checkpoint advances. The sample's graceful shutdown skips the final checkpoint on purpose, so that restarting the app replays events that the table then rejects.

### Table Storage Key Design

In [Azure Table storage](https://learn.microsoft.com/en-us/azure/storage/tables/table-storage-overview), an entity is identified by the `(PartitionKey, RowKey)` pair, and an insert fails with `409 Conflict` when the pair already exists. The **key pair is the deduplication mechanism,** so the key design deserves some attention.

Consider the entity:

```csharp
public class OrderEntity : ITableEntity
{
    public const string OrderRowKey = "Order";

    /*
     * The OrderId
     */
    public string PartitionKey { get; set; } = default!;
    /*
     * Constant
     */
    public string RowKey { get; set; } = OrderRowKey;
    public DateTimeOffset? Timestamp { get; set; }
    public ETag ETag { get; set; }

    public string CustomerEmail { get; set; } = default!;
    public double Total { get; set; }
    public DateTime PlacedAt { get; set; }
}
```

The sample uses `PartitionKey = OrderId` (Table Storage partition key not to confuse with Event Hubs parition keys) and a constant `RowKey` (`"Order"`). Two events with the same `OrderId` produce the same pair, so the second insert gets the `409`. Different order ids land in different partitions and never conflict.

The constant `RowKey` is a placeholder that makes the key deterministic: a point lookup only needs the `OrderId`. The pitfall is the one mentioned earlier: if two different orders share an `OrderId`, they collide, and the second one is wrongly dropped as a duplicate.

> Table storage key design has more to it than shown here, and it can have consequences on cost, performance and scalability. Learn more in the [partitioning strategy guidance](https://learn.microsoft.com/en-us/rest/api/storageservices/Designing-a-Scalable-Partitioning-Strategy-for-Azure-Table-Storage) on Microsoft Learn.

For brevity, the sample stores `Total` as a `double`, since Table storage has no decimal type. A production consumer should store amounts in minor units (cents) as an `Int64`, or as a string, to avoid rounding errors.

### Tradeoffs of Natural State

The main advantage is that the **deduplication state is the business state:** no TTL to size, no extra store to keep durable, and no window between the side effect and the record. The downsides are tied to what the natural state can express:

- **It only works for events that create something.** For an update event such as `OrderShipped` on an existing order, the order id is already stored, so a uniqueness constraint can't tell the first application from the second. The next technique addresses this.
- **Deleted entities can come back.** If an order is created and then hard deleted, a replayed creation event recreates the row, since nothing remembers it existed. Soft deletes or tombstones prevent this, at the cost of retaining data.
- **Each duplicate costs a failed write.** Exception driven handling gets noisy during a large replay, and a rejected write still reaches the service. In Azure Storage, a request that fails as expected, such as one rejected because the resource already exists, is reported as a [`ClientOtherError`](https://learn.microsoft.com/en-us/rest/api/storageservices/storage-analytics-logged-operations-and-status-messages#logged-request-status-messages), a status that Storage Analytics marks as **billable**.

  > Table storage is priced per transaction, so each duplicate adds to the bill (the amount is typically negligible per request). In Cosmos DB, a `409 Conflict` still consumes request units. In SQL, PostgreSQL's `INSERT ... ON CONFLICT DO NOTHING` or a `MERGE` statement avoids the exception.
- **The insert must be the only side effect.** The failure window closes because storing the order is the sole effect. Adding another one after the insert, such as sending an email, brings back the window of the first technique, since the two can't share a transaction.

The first technique works with any side effect but needs its own store. This one needs no extra store but only fits events that create state. The next technique handles events that update existing state.


## Remember Where You Left Off
**Type:** explicit deduplication, with an ordering position stored in the business data.

The previous technique only fits events that create something. An update event, such as a stock adjustment on an existing product, has no new row to reject, so a uniqueness constraint can't tell the first application from the second.

You can think of the solution as a [checkpoint]({{ site.url }}/article/azure-event-hubs-checkpoints-and-rewinding.html#event-hubs-checkpoints) at the application level. The consumer checkpoint remembers a position per partition; here the business data remembers a **position per entity.** An event whose position is at or below the stored one was already applied.

The code in this section comes from the `IdempotencyTechnique3` project of the same sample.

The consumer handles `StockAdjustedEvent`, emitted by an inventory system. Each event carries a relative `Delta`: a restock adds units and a sale removes units. Applying one twice corrupts the stock, which makes this a good fit.

```csharp
public record StockAdjustedEvent(
    string Sku,
    int Delta,
    string Reason,
    long Lsn,
    DateTime AdjustedAt);
```

The setup is the same as in the previous technique: a sender and a consumer running concurrently on a 3-partition event hub with 1 day of retention. The consumer relies on two elements:

- **A checkpoint store:** a blob container, updated every n events per partition.
- **An inventory table:** the natural state of the consumer, in Azure Table storage. It holds the stock of each product, and the position of the last adjustment applied to it.

As in the [previous technique](#rely-on-natural-state), there is no dedicated deduplication store.

### Where the Position Comes From

The `Lsn` field is the position. It is supplied by the producer, and it stands in for the log sequence number of a change in the source database. A typical source is [SQL Server change data capture (CDC)](https://learn.microsoft.com/en-us/sql/relational-databases/system-tables/cdc-capture-instance-ct-transact-sql), where each captured change carries a `__$start_lsn` column.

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

### The Position Is Stored With the State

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

The key design is the same as in [the previous technique](#table-storage-key-design): the `Sku` is the Table storage partition key, and the row key is a constant.

### Check, Then Write Conditionally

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

> "No race" holds only because the check and the write behave as one atomic step. The `ETag` fails the write if the entity changed since it was read, and the loop then reads again and re-checks the `Lsn`. A plain read, check, then unconditional write is a [check-then-act](https://jakob.jenkov.com/tutorials/java-concurrency/race-conditions-and-critical-sections.html#check-then-act-critical-sections) race: two consumers can both pass the check and apply the same delta, corrupting the stock. This also answers the **fencing** point from the [previous post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#designing-data-intensive-applications): a consumer that lost partition ownership fails its write, then finds the `Lsn` already applied. The sample runs a single consumer and never retries, so it doesn't demonstrate this; `MaxAttempts` bounds the retries.

### Tradeoffs of Trusting the Position

Like the previous technique, the **deduplication state is the business state.** On top of that, this technique works for update events, and has no TTL to size and no race to worry about (given the conditional write). The downsides all come from relying on the position:

- **The producer must supply a monotonic position.** The value must never go backwards, across runs and across producer restarts. In the sample, a clock moved back would break the simulation, and a counter restarting at 1 would make every new change look already applied.
- **The position can't detect gaps.** An `Lsn` is monotonic but not contiguous: it skips values. A check of `lsn > lastAppliedLsn` can't tell "the next change" from "a change is missing".
- **Out of order events lose data with deltas.** An older change that arrives after a newer one is skipped as already applied, and its delta is silently lost. The `o` key of the sample demonstrates it.
- **Partitioning by entity only helps up to a point.** Using the `Sku` as partition key keeps the events of a product ordered inside Event Hubs. It can't help when the producer publishes out of order, such as with concurrent publishers or a retry landing after a newer change.

The common root of the second and third downsides is the delta. If the event carried the full resulting state instead of a change, a skipped older event would lose nothing, since the newer one already contains it. The next technique builds on this.

## Use Declarative Events
**Type:** message semantics, with an ordering position as a safeguard.

The previous technique skips events with an `Lsn` at or below the stored one. This works for duplicates, but the `Lsn` check turned out to be risky with deltas: a skipped older event loses its change. This technique removes that risk by changing what the event carries.

The code in this section comes from the `IdempotencyTechnique4` project of the same sample. It reuses the setup of the [previous technique](#remember-where-you-left-off), so only the differences are covered here.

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

The `Lsn` comes from the same place as in the previous technique (a [source database position](#where-the-position-comes-from), simulated with clock ticks). The `Sku` is still the Event Hubs partition key, so the changes of a product are received in the order they were sent.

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

The rest of the repository is the one from [the previous technique](#check-then-write-conditionally): read the product, skip the change when `Lsn <= LastAppliedLsn`, otherwise write conditionally with the `ETag` read, and retry up to `MaxAttempts` when another writer won. The `Lsn` and the stock still change in the same write.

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

If skipping an older event is harmless, you might wonder whether the `ETag` conditional write is still needed. In my opinion it is, because of **fencing**, as discussed in [the previous technique](#check-then-write-conditionally).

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
- **Deletes need tombstones.** A stale or replayed change after a hard delete recreates the entity, as with [natural state](#tradeoffs-of-natural-state).

This technique fits consumers that **mirror the current state** of an entity, such as a read model or a cache, and where the producer can publish that state.

## Closing Thoughts

- **The techniques build on each other:** each one removes a limit of the previous one, and the last one (declarative events) builds on the position check of the third.
- **Declarative events remove the most:** no dedicated store, no TTL, and skipping an event loses nothing. They only fit consumers that mirror the state of an entity.
- **No technique is universal:** the right one depends on the side effect, the events and what the producer can guarantee.
- **Non-transactional side effects are out of scope:** sending an email or calling an external API can't share a transaction with the state, and needs more care than shown here.
- **More techniques exist,** for further reading:
    - Ideas from CRDTs (conflict-free replicated data types)
    - Leaning on the messaging system
    - Pure computation
    - Kafka transactions, currently in public preview in the Premium and Dedicated tiers of Event Hubs
    - Preventing duplicates at the source
    - Idempotent publishing in the Event Hubs SDK: the buffered producer has an `EnableIdempotentRetries` option
    - The Kafka idempotent producer (`enable.idempotence=true`) on the Kafka endpoint
    - Broker-side duplicate detection windows, as in Azure Service Bus
