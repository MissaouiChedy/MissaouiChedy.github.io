---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs<br>Part 3 - Rely on Natural State"
date: 2026-12-12
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: /imgs/IdempotentEventProcessingPart3Cover.webp
---

<p class="summary">
Idempotent event processing with natural state: using Azure Table storage's uniqueness constraint to reject duplicate orders, and the tradeoffs of relying on business data for deduplication.
</p>

<div class="img-container">
  <img src="{{ site.url }}/imgs/IdempotentEventProcessingPart3Cover.webp" width="693" height="462" alt="A delivery worker holding a parcel beside an occupied cubby in a 1960s city" fetchpriority="high" />
</div>

**UPDATE,** 12 Dec 2026 &mdash; Added notes on transactional event markers for updates and validating `409` conflicts, following [Discordbothost](https://www.reddit.com/user/Discordbothost/)'s [Reddit comment](https://www.reddit.com/r/AZURE/s/AinWdCdGxm) and [@userxnom](https://dev.to/userxnom)'s [dev.to comment](https://dev.to/userxnom/comment/3opla).

***

In [Part 2]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-2-remember-what-you-processed.html), a dedicated Redis store recorded the identifiers of processed events. It works with any side effect, but it adds a dependency, a TTL to size and a failure window between the side effect and the record.

In this post, you'll see how the business data can play the role of that record. An order stored in Azure Table storage becomes its own deduplication marker: the insert is the check, and the table's uniqueness constraint rejects duplicates. We also cover key design and the limits of the approach.

This is the second of four techniques. In the vocabulary of [Enterprise Integration Patterns]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#enterprise-integration-patterns), it uses *explicit deduplication*. For simplicity, the examples focus on one consumer's processing logic, and making non-transactional side effects safe is beyond the scope of this post.

<!-- TODO: Confirm the sample URL once the AzureEventHubsIdempotentProcessing folder is pushed to the BlogSamples repository -->
<i class="fa fa-github" aria-hidden="true"></i> **Full working sample** [is available on Github as usual.](https://github.com/MissaouiChedy/BlogSamples/tree/main/AzureEventHubsIdempotentProcessing)



## Rely on Natural State
**Type:** explicit deduplication, with the business data as the record.

Most consumers already persist something about the events they handle: an order, a payment, a customer profile. That **natural state** can answer "did I already process this event?" when it is keyed by an identifier the event carries.

Here we start relying on business specific details. The deduplication key is an application specific identifier in the event body, such as an order id, instead of event metadata such as `MessageId`. It is stable across producer retries, since it was assigned when the order was placed.

The code in this section comes from the `IdempotencyTechnique2` project of the `AzureEventHubsIdempotentProcessing` sample.

To process an `OrderPlacedEvent`, the consumer stores the order in an Azure Table storage table named `orders`. That's its only side effect.

```csharp
public record OrderPlacedEvent(
    string OrderId,
    string CustomerEmail,
    decimal Total,
    DateTime PlacedAt);
```

The console app runs a sender and a consumer concurrently on a 3-partition event hub with 1 day of retention. The consumer relies on two elements:

- **A checkpoint store:** a blob container, updated every 2 events per partition.
- **An orders table:** the natural state of the consumer, hosted in a storage account.

The consumer writes directly to the orders table, avoiding a separate deduplication lookup for each event.

## Where the Deduplication Key Comes From

Unlike [the previous technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-2-remember-what-you-processed.html), the sender doesn't assign a `MessageId`. The `OrderId` of the event body is the deduplication key, and it is assigned by the business logic once, when the order is placed.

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

## The Insert Is the Check

In the [first technique]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-2-remember-what-you-processed.html), the handler checked the processed events store, performed the side effect, then recorded the identifier. Here the order is stored with a single insert, and the table enforces uniqueness. Consider the repository:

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

The handler treats `409 Conflict` with `EntityAlreadyExists` as a duplicate and counts the event toward the next checkpoint:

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

This design maps to the checklist from the [Azure Architecture Center]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#azure-architecture-center-and-azure-functions) discussed in the first post:

- **Stable deduplication key:** the business `OrderId`, which survives redelivery.
- **Key and state in the same operation:** the key is part of the stored entity, so there is no failure window between processing an event and recording it.
- **Uniqueness constraint:** the table rejects a concurrent insert of the same order, so two consumers racing on the same event can't both succeed. The sample runs a single consumer and doesn't demonstrate this case.

The sample intentionally skips the final checkpoint during graceful shutdown. Restart the app to replay events after the last checkpoint and see the table reject duplicate inserts.

## Table Storage Key Design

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

The sample uses `PartitionKey = OrderId` (Table Storage partition key not to confuse with Event Hubs partition keys) and a constant `RowKey` (`"Order"`). Two events with the same `OrderId` produce the same pair, so the second insert gets the `409`. Different order ids land in different partitions and never conflict.

The constant `RowKey` is a placeholder that makes the key deterministic: a point lookup only needs the `OrderId`.

> Table storage key design has more to it than shown here, and it can have consequences on cost, performance and scalability. Learn more in the [partitioning strategy guidance](https://learn.microsoft.com/en-us/rest/api/storageservices/Designing-a-Scalable-Partitioning-Strategy-for-Azure-Table-Storage) on Microsoft Learn.

For brevity, the sample stores `Total` as a `double`, since Table storage has no decimal type. A production consumer should store amounts in minor units (cents) as an `Int64`, or as a string, to avoid rounding errors.

## Tradeoffs of Natural State

Using the orders table for deduplication has a few limits:

- **It only works for events that create something.** For an update event such as `OrderShipped` on an existing order, the order id is already stored, so a uniqueness constraint can't tell the first application from the second.
- **Updates can use a transactional event marker.** Insert a marker keyed by the event ID in the same transaction as the order change. In Table Storage, both entities must be in the same table and partition. A duplicate marker makes the transaction fail, so the update is not applied twice. See [Discordbothost](https://www.reddit.com/user/Discordbothost/)'s [Reddit comment](https://www.reddit.com/r/AZURE/s/AinWdCdGxm).
- **A `409` does not prove that an event is a redelivery.** A different order that reuses an `OrderId` gets the same response and would otherwise be checkpointed as a duplicate. On the conflict path, read the stored entity and compare immutable creation fields, or compare a stored hash of the creation payload. Matching data indicates a redelivery; a mismatch is an identifier collision or data-integrity issue and should raise an alert, not be reported as a duplicate. Decide explicitly how to recover before checkpointing past it. This distinction was raised in [@userxnom](https://dev.to/userxnom)'s [dev.to comment](https://dev.to/userxnom/comment/3opla).
- **Deleted entities can come back.** If an order is created and then hard deleted, a replayed creation event recreates the row, since nothing remembers it existed. Soft deletes or tombstones prevent this, at the cost of retaining data.
- **Each duplicate costs a failed write.** Exception driven handling gets noisy during a large replay, and a rejected write still reaches the service. In Azure Storage, a request that fails as expected, such as one rejected because the resource already exists, is reported as a [`ClientOtherError`](https://learn.microsoft.com/en-us/rest/api/storageservices/storage-analytics-logged-operations-and-status-messages#logged-request-status-messages), a status that Storage Analytics marks as **billable**.

  > Table storage is priced per transaction, so each duplicate adds to the bill (the amount is typically negligible per request). In Cosmos DB, a `409 Conflict` still consumes request units. In SQL, PostgreSQL's `INSERT ... ON CONFLICT DO NOTHING` or a `MERGE` statement avoids the exception.
- **The insert must be the only side effect.** If the handler sends an email after the insert, a crash between the two can leave the order stored and the email unsent. On replay, the handler skips the order as a duplicate.


## Closing Thoughts

Using natural state lets us reject duplicate creation events with the same write that stores business data. A stable key and uniqueness constraint prevent concurrent inserts from creating the same order twice.

Consider entity retention and additional side effects. Hard deletes and separate actions can still leave gaps in the protection.

In [Part 4: Remember Where You Left Off]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html), we'll explore how an ordering position stored with business data helps deduplicate updates to existing records.
