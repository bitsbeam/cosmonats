# Comparison

How Cosmonats compares with the tools Ruby apps use for background work, each checked against its own docs, changelog
and source in December 2026.

If something here is out of date, please [open an issue](https://github.com/bitsbeam/cosmonats/issues).

| Tool | Version | Runs on |
|---|---|---|
| Cosmonats | latest | NATS JetStream 2.14+ |
| [Sidekiq](https://github.com/sidekiq/sidekiq), with Pro and Enterprise | 8.1.8; Pro 8.1.7; Ent 8.1.2 | Redis |
| [Solid Queue](https://github.com/rails/solid_queue), with [Mission Control – Jobs](https://github.com/rails/mission_control-jobs) | 1.7.2; 1.3.1 | MySQL, PostgreSQL or SQLite |
| [GoodJob](https://github.com/bensheldon/good_job) | 4.24.2 | PostgreSQL |
| [Resque](https://github.com/resque/resque) | 3.2.0 | Redis |
| [Delayed::Job](https://github.com/collectiveidea/delayed_job) | 4.2.0 | a SQL database or MongoDB |
| [Que](https://github.com/que-rb/que) | 2.4.1 | PostgreSQL |
| [Sucker Punch](https://github.com/brandonhilkert/sucker_punch) | 3.3.0 | the app's own memory |
| [Backburner](https://github.com/nesquena/backburner) | 1.9.2 | beanstalkd |
| [Kicks](https://github.com/ruby-amqp/kicks), formerly Sneakers | 3.4.0 | RabbitMQ |
| [Shoryuken](https://github.com/ruby-shoryuken/shoryuken) | 7.0.4 | Amazon SQS |
| [Rocket Job](https://github.com/reidmorrison/rocketjob) | 8.0.0 | MongoDB |
| [Active Job continuations](https://api.rubyonrails.org/classes/ActiveJob/Continuation.html) | Rails 8.1.4 | any Active Job backend |
| [AcidicJob](https://github.com/fractaledmind/acidic_job) | 1.0.0.rc7 | its own tables, and an Active Job backend |
| [Gush](https://github.com/chaps-io/gush) | 5.0.0 | Redis, and an Active Job backend |
| [Temporal](https://github.com/temporalio/sdk-ruby) Ruby SDK | 1.13.0 | a Temporal server, or Temporal Cloud |
| [Karafka](https://github.com/karafka/karafka) | 2.6.1 | Kafka |
| [Hutch](https://github.com/ruby-amqp/hutch) | 2.0.0 | RabbitMQ |

In the tables, **Pro** and **Ent** mark a feature of a paid edition, and **plugin** a feature that needs a separate gem.

## Job queues

| | Cosmonats | Sidekiq | Solid Queue | GoodJob | Resque | Delayed::Job | Que |
|---|---|---|---|---|---|---|---|
| Delayed jobs | yes | yes | yes | yes | plugin | yes | yes |
| Cron | yes | Ent | yes | yes | plugin | plugin, stale | plugin |
| Cron changed at runtime | yes | pause and run now | add and remove | on/off and run now | plugin | no | — |
| Retries with backoff | yes | yes | Active Job's | Active Job's | plugin | yes | yes |
| Dead jobs kept and retried | yes | yes | yes | yes | yes | in a stale plugin | with SQL |
| Priorities | weighted queues | weighted queues | per job | per job | queue order | per job | per job |
| Concurrency limits | per class or key | Ent | per key | per key or label | plugin, stale | no | plugin |
| Unique jobs | same id within 2 min | Ent | no | through a limit of 1 | plugin, stale | no | plugin |
| Batches with callbacks | yes, nested | Pro, nested | yes | yes | no | no | no |
| Pause a queue | yes | Pro | yes | yes, experimental | all workers only | no | no |
| Web UI | built in | built in, more in Pro and Ent | Mission Control | built in | built in | plugin, stale | plugin |
| Without Rails | yes | yes | no | no | yes | with ActiveSupport | yes |
| License | MIT | LGPL-3.0; Pro and Ent paid | MIT | MIT | MIT | MIT | MIT |

Sidekiq is the most widely used of these, with a large ecosystem. Its cron, unique jobs and concurrency limits are
Enterprise features (from $269 a month per 100 threads), and batches and queue pausing are Pro ($995 a year).
Cosmonats ships all of them under MIT.

A queue in your SQL database (Solid Queue, GoodJob, Que, Delayed::Job) can do one thing a separate broker can't: a
job enqueued inside a database transaction only exists if the transaction commits. With Cosmonats, as with Sidekiq
or Resque, enqueue after the commit. Active Job does that for you with `enqueue_after_transaction_commit`.

## Other queues

| | Sucker Punch | Backburner | Kicks | Shoryuken | Rocket Job |
|---|---|---|---|---|---|
| Jobs survive a crash | no, kept in memory | yes, with beanstalkd's binlog | yes | yes | yes |
| Delayed jobs | in memory | yes | no | up to 15 minutes | yes |
| Cron | no | no | no | no | yes |
| Retries with backoff | no | yes | fixed delay | yes | yes |
| Dead jobs kept | no | buried | error queue | SQS dead-letter queue | yes |
| Web UI | no | stale project | RabbitMQ's own | no | yes |
| Active Job continuations | no | no | no | yes | no |
| License | MIT | MIT | MIT | LGPL-3.0 | Apache-2.0 |

These fit when you already run their broker. Sucker Punch runs jobs in threads of the app itself, so it needs nothing
else, and loses queued jobs when the process stops. Rocket Job's batches are different from the others': one job
whose input is split into slices, processed in parallel.

## Steps, waits and workflows

| | Cosmonats | Sidekiq | Active Job continuations | AcidicJob | Gush | Temporal |
|---|---|---|---|---|---|---|
| Steps that resume after a stop | yes | one cursor a job (iterable jobs) | yes | yes | no | yes, by replay |
| Values kept between steps | `ctx` | no | the cursor only | `ctx` | payloads | plain variables |
| Wait for a time without a worker | yes | no | no | by re-enqueueing by hand | a delay before a job | yes |
| Wait for a signal | yes | no | no | no | no | yes |
| Wait for the jobs a step fans out | yes | no | no | no | no | yes |
| Jobs one after another | chains | by hand, with Pro batches | no | steps of one job | yes | in code |
| A graph of jobs, branches in parallel | workflows | by hand, with Pro batches | no | no | yes | in code |
| Shown in a web UI | yes | Pro batch pages | no | no | no | yes |
| Extra infrastructure | none | none | none | its own tables | Redis and a job backend | a Temporal server |
| Without Rails | yes | yes | no | no | needs Active Job | yes |

Cosmonats keeps steps, waits and workflows in NATS, next to the queue, so there's nothing more to run.

Gush passes each job's output to the jobs that run after it. Cosmonats has no such passing between workflow nodes:
a node's jobs read what they need from your database.

Temporal goes further than any of these. A workflow is ordinary Ruby code, replayed from its history, so it can
branch on results, loop and start child workflows, while a Cosmonats workflow is a fixed graph recorded up front. In
exchange you run a Temporal cluster or pay for Temporal Cloud, workflow code has to be deterministic, and there's no
Active Job adapter.

Active Job continuations also run on Cosmonats, through its [Active Job adapter](18-active-job.md#continuations).
`Cosmo::Continuable` takes the same `step` API and adds the waits, `ctx` and `fan_out`.

## Streams

| | Cosmonats | Karafka | Hutch |
|---|---|---|---|
| Runs on | NATS JetStream | Kafka | RabbitMQ |
| Replay from a point in time or offset | yes | yes | no |
| Consumers share the load | yes | yes | yes |
| Pause and resume | yes, in the web UI | in code; in the web UI with Pro | no |
| Background jobs too | yes, a full queue | an Active Job adapter; delayed jobs and cron need Pro | no |
| Web UI | built in | built in, more with Pro | no |
| License | MIT | LGPL-3.0; Pro paid | MIT |

Karafka is the choice when your events already live in Kafka, and its ecosystem (connectors, schema registry, other
languages) matters more than running one system for both jobs and streams. Hutch passes messages between services
over RabbitMQ, without a job queue.

## Multiple datacenters

Cosmonats gets this from NATS: a stream can be replicated across servers, and leaf nodes and superclusters span
regions with a config block. Sidekiq Pro can shard jobs across several Redis servers, and the SQL-backed queues follow
whatever replication your database has. Karafka can talk to several Kafka clusters. Temporal replicates across regions
on Temporal Cloud, and as an experimental feature when you host it yourself.
