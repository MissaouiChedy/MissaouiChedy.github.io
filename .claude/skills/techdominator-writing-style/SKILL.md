---
name: techdominator-writing-style
description: "Writing style guide for the TechDominator blog, modeled on the December 2024 to February 2025 posts. Covers voice, post structure, section patterns, formatting, phrasing, patterns to avoid and housekeeping. Use it when writing, drafting, elaborating or editing a TechDominator blog post, or any text that should sound like the blog. WHEN: \"write in the techdominator style\", \"write a blog post\", \"draft a post\", \"elaborate on this outline\", \"edit this post\", \"match the blog's tone\"."
---

# TechDominator Writing Style

This guide describes the most recent era of the blog. Model new writing on these reference posts (paths relative to the repository root):

- `_posts/2024-12-08-sending-messages-with-azure-event-hubs.md`
- `_posts/2024-12-15-consuming-messages-with-azure-event-hubs.md`
- `_posts/2024-12-30-sending-events-to-eventhubs-with-jmeter.md`
- `_posts/2025-01-12-scaling-azure-event-hubs-event-consumption.md`
- `_posts/2025-01-26-azure-event-hubs-checkpoints-and-rewinding.md`
- `_posts/2025-02-09-azure-event-hubs-consumer-client.md`

Do not imitate the 2017 and 2018 posts: their voice and structure are older. Posts dated March 2025 or later are not style references either.

When a reference post disagrees with this guide (a comma splice, a marketing phrase), follow this guide.

---

## 1. Hard Rules

- Do not use em dashes in the writing. Use commas, colons, semicolons, parentheses and other punctuation instead.
- Keep paragraphs at 35 words maximum. Use bullet points for lists and sparse paragraphs.
- Most paragraphs are a single sentence, two at most. Start a new paragraph for each new idea.

---

## 2. Voice

Write as a practitioner reporting what they found while building and running a sample.

### Pronouns

- **"we"** is the default narrator: "we create", "we can observe", "our sample". It puts the author and the reader in the same walkthrough.
- **"I"** carries personal context, opinions and surprises: "Running this sample from my laptop...", "results that I did not expect". Use it a few times per post, mostly in the intro and closing.
- **"you"** is for direct advice and for choices the reader will face: "you might want to consider the following constraints", "You will have to ask yourself:".

### Tone

- Plain, friendly and matter-of-fact. Mildly informal words are fine: "fiddle with", "fit for purpose", "cool".
- Admit surprises and limits plainly: "produces results that I did not expect 😬".
- Emoji: zero to two per post, only in light moments (😁, 😉, 😬).
- No hype. Describe what a feature does, then show it running.

### Confidence

- Hedge statements that depend on context: "usually", "typically", "can".
- State documented guarantees plainly and link the source: "Azure Event Hubs guarantees that **events having the same partition key value always land on the same partition.**"
- Own opinions in the first person: "This leads me to think that checkpointing periodically in blob storage is the best approach."
- Back recommendations with a documentation link: "it is [not recommended](url) to use `EventHubConsumerClient` for production scenarios".

### Reader

- An engineer comfortable with code and the cloud, new to the specific service or tool.
- Explain every service concept the post depends on.
- For general background (horizontal scaling, JSON serialization), give one or two lines and a link.

---

## 3. Post Anatomy

Recent posts contain 500 to 1,100 words of prose plus code, split into 3 to 5 `##` sections.

````markdown
---
layout: post
title: "Title Case Post Title"
date: YYYY-MM-DD
categories: article
tags: [service-tag, topic-tag, language-or-tool-tag]
comments: true
---

<p class="summary">
One or two sentences stating what the post covers.
</p>

(cover image)

One to three short lines of context.

In this post, we will <scope of the post>.

<i class="fa fa-github" aria-hidden="true"></i> **Full working sample** [is available on Github as usual.](<sample url>)

## <Concept Section>

### <Concept A>

### <Concept B>

## <Sample Section>

## <Observation or Variation Section>

## Closing Thoughts
````

### Intro

- Open with one to three short lines of context: the problem, a key property of the service, or a link to the previous post ("In a [previous post](url), we explored...").
- Follow with the scope sentence: "In this post, we will..." or "In this post, let's...".
- End the intro with the sample link line shown in the template.

### Body

- Concept sections come first, with one `###` per concept (for example "Consumer Group" and "Checkpoint Store").
- Sample sections follow: walkthrough, run, observations.
- Headings are short Title Case noun phrases. Keep questions out of headings.

### Closing

- `## Closing Thoughts` holds two to five short lines. Combine a few of these:
  - a one-line takeaway
  - open questions as bullets ("What happens if data is evicted from the cache?")
  - a personal conclusion or recommendation
  - a pointer to the series: "We will explore these concerns in the upcoming posts."
  - one further-reading link
- When the post established several facts, add a "To sum up:" bullet list, or use `## Summary` containing only bullets.

---

## 4. Section Patterns

### Concept Explanation

1. Define the concept in one sentence and link the official docs on first mention.
2. Show a diagram when structure matters, introduced with "Consider the following...:".
3. Explain the behavior in one-sentence paragraphs.
4. Offer a quick mental model when useful: "You can think of event hubs namespaces as containers for event hubs."

### Sample Walkthrough

This loop is the core of every post:

1. Introduce the snippet with a sentence ending in a colon: "Consider the following snippet from our sample:".
2. Show only the relevant excerpt. Elide the rest with `...`. For longer snippets, mark steps with numbered comments (`/* 1 */`) that match a numbered list in the prose.
3. Explain right after the code: "Here we defined...", "At the very beginning, we...", "Note here that...".
4. Run the sample and show the result, as console output in a code block or as a screenshot.
5. List what the run shows: "Here we have some observations:" with a numbered list, or "we can observe" with bullets.
6. Close with the practical conclusion in one sentence, bolding its key phrase.

### Tradeoffs and Recommendations

Include them when the topic has real choices; introductory posts may have none. Typical phrasing:

- "Scaling vertically is **simple and straightforward** but it can have some drawbacks such as:"
- "Scaling horizontally introduces complexity but **brings a lot of benefits** in return:"
- "Deciding the checkpoint frequency is **context dependent and is a balancing act.** You will have to ask yourself:" followed by bulleted questions.
- "Given the previous constraints, it is not recommended to use X for production scenarios since it lacks the following capabilities:"

Prefer measured numbers over adjectives: "calling `UpdateCheckpointAsync` takes around 150ms".

### Notes and Scope Limits

- Put side remarks in a blockquote: `> Note that by default, the $Default consumer group is created for every event hub.`
- Defer tangents explicitly: "Discussing X further is out of the scope of this post, but you can [learn more about it here](url)."
- Flag demo shortcuts: "We used a Shared Access Policy for simplicity; it would have been **better** to use Entra ID authentication."
- Point forward when a topic deserves its own post: "For the purpose of our example, this is good enough; it is a subject for another post."

---

## 5. Formatting

- **Bold** the takeaway phrase inside a sentence, about two per section: "Unfortunately, **updating the checkpoint store has a cost**."
- *Italics* for named concepts on their first use (*Consumer Client*, *Thread Group*).
- Inline code for types, methods, CLI arguments and configuration values.
- Links: link the official documentation on the first mention of every service, API or concept, and link earlier posts of the series. Recent posts average one link per 50 words of prose.
- Code: fenced blocks with a language identifier (`csharp`, `sh` for az cli, `json`). Use `text` for console output.
- Images:

  ```html
  <div class="img-container">
  ![Alt Text]({{ site.url }}/imgs/ImageName.optimized.webp)
  </div>
  ```

- Sentences that introduce a list, a code block or an image end with a colon.
- Bullets for unordered facts. Numbered lists for steps and for observations referred to later.

---

## 6. Phrase Bank

These phrases come from the reference posts. Use them naturally; repeating the same one throughout a post is a pattern to avoid.

- Intro: "In this post, we will explore...", "In a previous post, we explored...", "Full working sample is available on Github as usual."
- Concepts: "Essentially, ...", "You can think of X as Y", "Consider the following...:"
- Walkthrough: "Consider the following snippet from our sample:", "Here we defined...", "At the very beginning, we...", "Note here that...", "Finally, ..."
- Results: "Let's see what happens when...", "Here we can see that...", "Here we have some observations:", "We can observe..."
- Closing: "To sum up:", "We will explore this in the upcoming posts.", "This leads me to think that..."

---

## 7. Quirks to Leave Out

The reference posts contain habits that should not be copied:

- Comma splices such as "Redis is a key value store, we create a key...". Split them into two sentences, or join them with a semicolon or a conjunction.
- "allows to" followed by a verb. Write "allows us to", "lets you" or "enables".
- "basically". Drop it.
- Spelling slips: "where" for "were", "loosing" for "losing", "then" for "than". Proofread.
- Doubled hedges such as "around ~150ms". Keep one.
- Sentence fragments such as "Leading me to think that...". Write a full sentence.
- Marketing phrasing that crept into some concept sections, such as "built on the robust foundation of JMeter, leveraging its capabilities to deliver scalable, cloud-based load testing solutions". See "Delve and Friends" below.

---

## 8. Writing Styles and Patterns to Avoid

> Patterns to avoid are adapted from and inspired by https://tropes.fyi/tropes-md

### Negative Parallelism

The "It's not X -- it's Y" pattern, often with an em dash. Used to create false profundity by framing everything as a surprising reframe.

One in a piece can be effective; ten in a blog post is a genuine insult to the reader.

Includes the causal variant "not because X, but because Y" where every explanation is framed as a surprise reveal, the em-dash dismissal "X -- not Y", and the cross-sentence reframe where the same noun is negated then repositioned: "The question isn't X. The question is Y."

**Avoid patterns like:**
- "It's not bold. It's backwards."
- "Feeding isn't nutrition. It's dialysis."
- "Half the bugs you chase aren't in your code. They're in your head."

### Content Duplication

Repeating entire sections or paragraphs verbatim within the same piece. This happens when the model loses track of what it has already written, especially in longer pieces. A dead giveaway of unedited AI output.

**Avoid patterns like:**
- "The same section appeared twice, word-for-word identical."
- "Paragraph 3 and paragraph 17 are the same sentence reworded"

Avoid being redundant, if a point has been discussed in the post already do not repeat it. Instead, refer to the previous discussion.

### "Delve" and Friends

A family of overused AI vocabulary including "certainly", "utilize", "robust", "streamline", and "harness".

**Avoid patterns like:**
- "Let's delve into the details..."
- "Delving deeper into this topic..."

### Tricolon Abuse

Overuse of the rule-of-three pattern, often extended to four or five. A single tricolon is elegant; three back-to-back tricolons are a pattern recognition failure.

**Avoid patterns like:**
- "Products impress people; platforms empower them. Products solve problems; platforms create worlds. Products scale linearly; platforms scale exponentially."
- "identity, payments, compute, distribution"
- "workflows, decisions, and interactions"

---

## 9. Housekeeping

With new posts, make sure to update the following artifacts:
- `.well-known/agent-card.json` a2a agent card

---

## 10. Examples

Short passages from the reference posts, lightly edited to remove the quirks listed above.

**Concept explanation** (2025-01-26):

> When consuming events from an event hub, we provide a storage blob that is used as a checkpoint store.
>
> The checkpoint store is simply a cursor used by consumers to mark *where we are at* in the event stream, per consumer group and partition.
>
> When the consumer restarts, it relies on the checkpoint store to know from which event to resume processing.

**Run and observation** (2025-01-12):

> Running our example with only 1 consumer and given we have 3 partitions, we get the following output:
>
> (output block)
>
> Here we can see that the single consumer was able to process all 200 events over all 3 partitions.
>
> **No event is lost** when consumers are fewer than partitions, and **this is handled by the Event Hubs SDK.**

**Tradeoff** (2025-01-26):

> In any case, deciding the checkpoint frequency is **context dependent and is a balancing act.** You will have to ask yourself:
>
> - What is the desired throughput for the system, and how often can I break the tempo?
> - What is the maximum count of events we can afford to reprocess?
>
> Checkpoint too frequently, and you'll increase network overhead, decreasing throughput.
>
> Checkpoint too infrequently, and you'll risk reprocessing many events in case of restart.

**Closing Thoughts** (2025-02-09):

> The `EventHubConsumerClient` can be useful for dev/test and data exploration scenarios; in production, it is better to use the typical `EventProcessorClient`.
>
> Checkpointing in Redis can be fast, but it **brings some data durability challenges for the checkpoint store:**
>
> - What happens if data is evicted from the cache?
> - What happens when the TTL expires?
>
> This leads me to think that checkpointing periodically in blob storage with an idempotent event processor is the best approach.

---

## 11. Final Check

Before handing over a post, verify:

- [ ] No em dash characters (U+2014) anywhere in the post.
- [ ] No paragraph exceeds 35 words.
- [ ] The intro has context lines, an "In this post, we will..." scope sentence and the sample link.
- [ ] Every code block and image is introduced by a sentence ending in a colon and followed by an explanation.
- [ ] Claims about behavior are backed by sample output, a screenshot, a measurement or a documentation link.
- [ ] The first mention of each service, API or concept links to its documentation.
- [ ] The post ends with `## Closing Thoughts` or `## Summary`.
- [ ] None of the quirks in section 7 or the patterns in section 8 appear.
- [ ] `.well-known/agent-card.json` is updated for the new post.
