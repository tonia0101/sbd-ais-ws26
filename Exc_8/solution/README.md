# Exercise 8: The crash report, live

| | Exercise 7 (batch) | Exercise 8 (stream) |
|---|---|---|
| Input | a finished range of records per run | records that never stop, some late |
| Remembers where it stopped | your choice: state file, lake, ... | Spark's *checkpoint* |
| Question | is every record there exactly once? | **when is an interval complete?** |


**Two teams read the alerts:**

| Team | Needs |
|---|---|
| **On-call engineer** | an alert at most **20 s** after the interval ends, for 95 % of the problems (*p95*) |
| **Operations team** | a **correct** report (at least 99 % of the rows), late records included |

- *p95* (95th percentile): 95% of alerts arrive within the time, slowest 5% may take longer; *p50* (median): half of them

- The catch: 5 % of the records arrive **late**, by up to 30 s (phones keep
their logs while offline). Waiting for them makes the alerts slow; not
waiting makes the report wrong.

**Your task:** choose an architecture that decides who waits, implement it in
a few lines, and check what each team gets.

## Example (section 5 in the notebook) 

```
   1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   47 s  the query stopped right after writing alerts (simulated crash)
   49 s  query restarted from its checkpoint
  131 s  260,000 records written (13,015 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 669 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 6.5 s · p95 7.0 s         MET
  problems paged                                        610 of 669 (91.2 %)
  messages in crash_alerts → pages                      688 → 610
    ignored: repeats (written again after the restart)  78
    ignored: updates (a new count, same problem)        0

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             582 of 669 (87.0 %)           NOT MET
    missing: a problem not in the report                59
    wrong count                                         28
    extra: in the report, but not a problem             0
    for example (interval in UTC):
      user_1653  09:49:20-09:49:30   report: 3     truth: 4     1 of its crashes arrived 12 s late
      user_1879  09:49:20-09:49:30   report: 4     truth: 5     1 of its crashes arrived 22 s late
      user_1202  09:49:20-09:49:30   report: none  truth: 3     1 of its crashes arrived 16 s late
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 7.0 s, needs ≤ 20 s) · operations team NOT served (87.0 % correct, needs ≥ 99 %)
```

```
written at  interval (UTC)       after its end   user       crashes
09:51:16    09:51:00-09:51:10            6.4 s   user_1682        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1854        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1123        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1026        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1264        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1563        4
09:51:16    09:51:00-09:51:10            6.4 s   user_1440        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1246        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1134        3
09:51:16    09:51:00-09:51:10            6.4 s   user_1475        3
```

The engineer is served, but the operations team is not: records that arrive more than 5 s late are
dropped by the watermark (59 missing problems, 28 wrong counts). All rows of an interval are written
together, about 6-7 s after its end: `append` writes an interval once, when the watermark closes it,
plus the time of one micro-batch.



## 3 Architectures
**Choose an architecture:**

   - **A — Wait:** one stream that waits long enough for late records
     (watermark 30 s). Every alert is final.
   - **B — Alert early, correct later:** one stream that sends an alert as
     soon as it sees 3 crashes and a new version whenever the count changes
     (output mode `update`). Readers keep the latest version of each alert.
   - **C — Stream for speed, batch for correctness (Lambda):** a fast stream
     for the on-call engineer; the operations team gets a report computed in
     batch from the lake, with Exercise 7's job.

**Task**
Which architecture, why and what it costs: which team waits, what every reader of `crash_alerts`must do, or whether the alerts and the report can disagree.


## 1. Decision: Architecture B (alert early, correct later)

**Chosen:** one stream with watermark **30 s** and output mode **`update`**.

### The problem
With the example (watermark 5 s, `append`), the on-call engineer was served (p95 7.0 s), but the
operations team was not (87.0 % correct). 5 % of the records arrive up to 30 s late, and Spark drops
every record that arrives after the watermark has closed its interval (5 s after its end): 59 problems
missing, 28 wrong counts (e.g. user_1879: report 4, truth 5, one crash arrived 22 s late).
With one `append` stream, the watermark can only be short (fast, incomplete) or long (complete, slow):
the architecture has to decide who waits.

### A vs. B vs. C

| | A: wait | **B: alert early, correct later** | C: Lambda |
|---|---|---|---|
| setup | 1 stream, 30 s, `append` | **1 stream, 30 s, `update`** | fast stream + batch job over the lake |
| on-call engineer (≤ 20 s) | no: every alert waits for the watermark, about 31-32 s (expected, not measured) | **yes: first alert as soon as the count reaches 3** | yes: fast stream |
| operations team (≥ 99 %) | yes | **yes: latest message includes late records** | yes: batch recounts everything |
| messages per problem | 1 (final) | **several (updates)** | 1 per path |
| can alert and report disagree? | no | **no (one stream)** | yes (alert 3, report 4) |
| who waits? | everyone | **only ops, for the final count (about 30 s)** | ops, for the batch run |
| extra cost | more state | **more state, readers must deduplicate** | two systems, `ops_report()` |

**Why B:** it is the only option that serves both teams with **one query and two changed values**.
A is too slow for the engineer; C serves both but needs two systems whose results can disagree.

### How B serves both teams
Both teams read the same topic `crash_alerts`, keyed by interval + user:
- the **pager** keeps the *first* message per key: paged as soon as the count reaches 3, often even
  before the interval is over;
- **ops_view** keeps the *latest* message per key: the final count, late records included.

### What B costs
- **Readers must deduplicate by key:** the same key can come several times (updates with a new count,
  repeats after a restart). A reader that reacts to every message would page the engineer several times.
- **The first alert is not final:** it can show a lower count than the final report (page at 3, final 4);
  a row can change until the watermark has passed its interval.
- **More state:** Spark keeps every interval open for 30 s (see `ui-state.png`). Records later than 30 s
  would still be dropped.

### When C would be better
If records could arrive hours late (B would have to keep the state that long), if a reader only accepts
final values, or if the report must be recomputed over historical data (e.g. after a bug fix).


**Result of my run:** on-call engineer p95 = 14.8 s (needs ≤ 20 s), operations team 100.0 % correct
(needs ≥ 99 %). Both teams are served (full output in section 4).

**Before / after:**

| | Example (watermark 5 s, `append`) | My query B (watermark 30 s, `update`) |
|---|---|---|
| delay of the page p50 / p95 | 6.5 s / 7.0 s | −1.3 s / 14.8 s |
| on-call engineer (p95 ≤ 20 s) | met | met |
| problems paged | 610 of 669 (91.2 %) | 616 of 616 (100.0 %) |
| operations team rows correct (≥ 99 %) | 582 of 669 (87.0 %), not met | 616 of 616 (100.0 %), met |
| missing / wrong count | 59 / 28 | 0 / 0 |
| messages → pages | 688 → 610 | 791 → 616 |
| ignored repeats / updates | 78 / 0 | 2 / 173 |
| late rows dropped by watermark | yes (late records > 5 s) | 0 |
| state rows (Spark UI) | about 400-1,000 | about 2,000–2,500 |


## 2. My query in Spark

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")  # wait as long as the latest records
    return write_alerts(crash_report(records), mode="update")           # alert early, new version on every change
```

**Micro-batches and the alert delay** (`ui-delay.png`):

![Batch Duration and Global Watermark Gap](ui-delay.png)

- Spark runs the query in micro-batches: each one reads the records that arrived since the last one,
  updates the counts and writes the changed rows to `crash_alerts`. A **micro-batch takes about
  0.4-0.65 s** and the next one starts right after, so Spark looks at new records about twice a second.
- The **Global Watermark Gap is constantly about 30 s**: the gap between the time of a micro-batch and
  the watermark. The watermark is the newest event time seen minus 30 s (my setting), and most records
  arrive on time, so the watermark is always about 30 s behind the current time.
- In `update` mode the watermark does **not** delay the first alert: a row is written in the micro-batch
  in which the count of an interval reaches 3. That is why **p50 is -1.3 s** (half of the pages came
  before the interval was even over). The **p95 of 14.8 s** does not come from Spark (a micro-batch adds
  less than 1 s) but most likely from problems whose 3rd crash was itself a late record: the alert can only be sent
  when that record arrives, up to 30 s late.
- In the example (`append`, 5 s) it was the other way round: every alert waited for the watermark
  (5 s) plus one micro-batch, so all rows of an interval came together about 7 s after its end.

**State and watermark: what the query keeps and loses** (`ui-state.png`):

![Total State Rows and Late Rows Dropped](ui-state.png)

- **Keeps:** the state is one count per (10-second interval, user). Spark keeps it between micro-batches
  until the watermark has passed the end of the interval, i.e. about 30 s after the interval ends. With
  30 s, about 4 intervals are open at the same time, so the query keeps **about 2,000-2,500 state rows**,
  far more than the example with 5 s (about 400-1,000 state rows, only 1-2 intervals open). The sawtooth in the graph is the watermark at work: the state grows
  while records arrive and drops every 10 s, when the watermark closes the oldest interval and Spark
  removes its counts.
- **Loses:** **0 late rows dropped by the watermark**: no record was lost, because no record is more
  than 30 s late. That is why the operations team gets 100 % (the example dropped every record more than
  5 s late). A record later than 30 s would still be dropped.

**Checkpoint: what the restart reused** (`ui-runs.png`):

![The runs of crash_alerts](ui-runs.png)

- My check made two runs of `crash_alerts` (the top two rows; the bottom two are the example). Both have
  the **same ID** (`d2e70467…`) but a **different Run ID** (`5c98f040…` FAILED at the simulated crash,
  `b01ba8d5…` FINISHED): the ID is stored in the checkpoint, so Spark knows it is the same query; every
  start is a new run.
- The restart reused the **checkpoint**: the Kafka offsets where the query stopped, the number of the last
  micro-batch (the new run continued counting up to batch 222 instead of starting at 0) and the **state**
  (the open counts). It did not read `logs` from the beginning and did not lose the counts of the open
  intervals.
- The checkpoint is noted only *after* a micro-batch has been written. The crash came in between (written
  to Kafka, not yet in the checkpoint), so after the restart Spark ran that micro-batch again and wrote its
  rows a second time: **at-least-once**, which causes the repeats in section 3.
- **Exercise 7:** the checkpoint behaves like **architecture A (state file)**. The position (the Kafka
  offsets) is stored in the checkpoint, **separately** from the data (the topic `crash_alerts`), and it
  is saved only **after** the micro-batch has been written. Data and position cannot be updated in one
  single step, so a stop after writing but before saving the position writes the same rows again:
  **duplicates** (2 repeats in my run, 78 in the example), exactly like A in Exercise 7. Spark does not
  remove them in `crash_alerts` (unlike B of Exercise 7, there is no atomic commit into the topic);
  instead the readers deduplicate by key (interval + user), like C of Exercise 7: the pager keeps the
  first message, `ops_view` the latest. What Spark adds compared with A: the checkpoint stores not only
  the position but also the **state** (the open counts), so the counts continue correctly after the
  restart.

## 3. The pager

In my run, `crash_alerts` contained **791 messages for 616 problems**; the pager ignored **175**:

- **173 updates** (same key, new count): output mode `update` writes a new version of an alert whenever
  the count changes, e.g. a late crash raises a problem from 3 to 4. For the on-call engineer it is the
  same problem, so no new page; the operations team (`ops_view`) keeps exactly these latest versions.
- **2 repeats** (same key, same count): the micro-batch at the simulated crash was written to Kafka but not
  yet noted in the checkpoint, so Spark wrote it again after the restart (at-least-once). In `update`
  mode a micro-batch contains only the few rows that just changed, so there were only 2 repeats; in the
  example (`append`) a micro-batch contained a whole finished interval, so 78 rows were repeated.

**Without its `if`**, the pager would page for every message: **791 pages instead of 616**, the engineer
would be paged several times for the same problem (once per update and once per repeat). The `if` makes
the reader idempotent: it deduplicates by key (interval + user) and keeps only the first message.

## 4. Output of `check_all`

```
    1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   46 s  the query stopped right after writing alerts (simulated crash)
   48 s  query restarted from its checkpoint
  131 s  260,000 records written (13,015 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 616 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 -1.3 s · p95 14.8 s       MET
    (negative: paged before the interval was over)
  problems paged                                        616 of 616 (100.0 %)
  messages in crash_alerts → pages                      791 → 616
    ignored: repeats (written again after the restart)  2
    ignored: updates (a new count, same problem)        173

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             616 of 616 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 14.8 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```
