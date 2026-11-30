---
layout: post
title: "Idempotent Event Processing With Azure Event Hubs<br>Part 3 - Rely on Natural State"
date: 2027-11-30
categories: article
tags: [azure-event-hubs, event-processing]
comments: true
lcp_image: 
---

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

The consumer handles an `OrderPlacedEvent`, and its side effect is to store each order in an Azure Table storage table named `orders`. Storing the order is the only side effect, and the stored order is the record of what was processed.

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

There is no processed events store. This removes a dependency, a round trip per event and a TTL to reason about. The natural state store must be available for the consumer to make progress, which is already the case, since the consumer can't do its job without it.

### Where the Deduplication Key Comes From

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

### The Insert Is the Check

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

This design maps to the checklist from the [Azure Architecture Center]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-1.html#azure-architecture-center-and-azure-functions) discussed in the first post:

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

The sample uses `PartitionKey = OrderId` (Table Storage partition key not to confuse with Event Hubs partition keys) and a constant `RowKey` (`"Order"`). Two events with the same `OrderId` produce the same pair, so the second insert gets the `409`. Different order ids land in different partitions and never conflict.

The constant `RowKey` is a placeholder that makes the key deterministic: a point lookup only needs the `OrderId`. The pitfall is the one mentioned earlier: if two different orders share an `OrderId`, they collide, and the second one is wrongly dropped as a duplicate.

> Table storage key design has more to it than shown here, and it can have consequences on cost, performance and scalability. Learn more in the [partitioning strategy guidance](https://learn.microsoft.com/en-us/rest/api/storageservices/Designing-a-Scalable-Partitioning-Strategy-for-Azure-Table-Storage) on Microsoft Learn.

For brevity, the sample stores `Total` as a `double`, since Table storage has no decimal type. A production consumer should store amounts in minor units (cents) as an `Int64`, or as a string, to avoid rounding errors.

### Tradeoffs of Natural State

The main advantage is that the **deduplication state is the business state:** no TTL to size, no extra store to keep durable, and no window between the side effect and the record. The downsides are tied to what the natural state can express:

- **It only works for events that create something.** For an update event such as `OrderShipped` on an existing order, the order id is already stored, so a uniqueness constraint can't tell the first application from the second. The [next post]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html) addresses this.
- **Deleted entities can come back.** If an order is created and then hard deleted, a replayed creation event recreates the row, since nothing remembers it existed. Soft deletes or tombstones prevent this, at the cost of retaining data.
- **Each duplicate costs a failed write.** Exception driven handling gets noisy during a large replay, and a rejected write still reaches the service. In Azure Storage, a request that fails as expected, such as one rejected because the resource already exists, is reported as a [`ClientOtherError`](https://learn.microsoft.com/en-us/rest/api/storageservices/storage-analytics-logged-operations-and-status-messages#logged-request-status-messages), a status that Storage Analytics marks as **billable**.

  > Table storage is priced per transaction, so each duplicate adds to the bill (the amount is typically negligible per request). In Cosmos DB, a `409 Conflict` still consumes request units. In SQL, PostgreSQL's `INSERT ... ON CONFLICT DO NOTHING` or a `MERGE` statement avoids the exception.
- **The insert must be the only side effect.** The failure window closes because storing the order is the sole effect. Adding another one after the insert, such as sending an email, brings back the window of the first technique, since the two can't share a transaction.


## Closing Thoughts

Using the business data as the deduplication record removes the extra store, the TTL and the failure window, because the key and the state are written in a single atomic insert. The table's uniqueness constraint does the rest, even when two consumers race on the same event.

The technique only fits events that create something. An update event has no new row to reject. The next post, [Part 4 - Remember Where You Left Off]({{ site.url }}/article/idempotent-event-processing-with-azure-event-hubs-part-4-remember-where-you-left-off.html), stores an ordering position in the business data to handle updates.
