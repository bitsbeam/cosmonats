# Batches

A batch groups jobs together and runs a callback once all of them have finished.

```ruby
batch = Cosmo::Batch.new
batch.jobs do
  ImportJob.perform_async(1)
  ImportJob.perform_async(2)
end
batch.on(:complete, NotifyUser, user_id: 1)  # runs once every job has finished, whether it passed or failed
batch.on(:success, NotifyUser, user_id: 1)   # runs only if none of them failed

class NotifyUser
  def on_complete(status, opts)
    UserMailer.batch_done(opts[:user_id], status[:succeeded], status[:total]).deliver_later
  end

  def on_success(status, opts)
    UserMailer.batch_succeeded(opts[:user_id]).deliver_later
  end
end
```

The callback is a plain Ruby class, not a job: it has an `on_complete` or `on_success` method instead of `perform`.
Cosmo runs it on the job workers, not on the thread that happened to finish the batch. It gets two arguments:

- `status`: the batch id and its counts, `{ bid:, total:, succeeded:, failed: }`.
- `opts`: the options you passed to `on`, such as `user_id: 1` above.

## Adding jobs

Only jobs enqueued inside a `jobs` block join the batch. A job enqueued anywhere else isn't part of it.

Call `jobs` at least once, even with an empty block. A batch that never gets a `jobs` call never finishes.

## Callbacks

- `:complete` runs once every job has finished, whether it passed or failed.
- `:success` runs only if no job failed for good, that is, none was dead-lettered or dropped after its retries.

You can register a callback before or after calling `jobs`. A callback registered after the batch has already
finished still runs.

## Retried jobs: `jobs(retriable: true)`

`jobs` keeps the batch open while its block runs, and lets it finish when the block ends. That breaks when the job
running the block is stopped halfway, for example by a deploy, and then retried. The batch finishes as soon as the jobs
published so far are done, and it ignores the jobs the retry publishes.

In that case, pass `retriable: true`, and give the jobs fixed ids, so the retry doesn't enqueue the same job twice:

```ruby
class SliceJob
  include Cosmo::Job
  options retry: 3

  def perform(batch_id, rows)
    batch = Cosmo::Batch.new(bid: batch_id)
    batch.on(:complete, NotifyUser, user_id: 1)

    batch.jobs(retriable: true) do
      RowJob.set(jids: rows.map { "#{batch_id}-#{_1}" }).perform_bulk(rows.map { [_1] })
    end
  end
end
```

Say `SliceJob` has 6 rows. It's stopped after publishing 3 of them, and then it's retried:

| | `jobs { }` | `jobs(retriable: true) { }` |
|---|---|---|
| First run, stopped halfway | the batch finishes once the 3 published jobs are done | the batch stays open |
| Retry | publishes rows 4-6, but the batch has already finished | skips rows 1-3, publishes rows 4-6 |
| `:complete` callback | runs once, too early, with `total: 3` | runs once, after all 6 rows, with `total: 6` |
| Rows 4-6 failing | not counted | counted in `failed` |

The block runs again on every retry, so use `retriable: true` only in jobs that are retried. If the block raises and
the job isn't retried, the batch stays open. Use it for one `jobs` call per batch.

## Nested batches

A running job can start a batch of its own, nested in the batch the job belongs to:

```ruby
class ImportJob
  include Cosmo::Job

  def perform(account_id)
    sub_batch = Cosmo::Batch.new(parent: batch_id)  # batch_id is the batch this job belongs to, if any
    sub_batch.jobs { SyncRecordJob.perform_async(account_id) }
  end
end
```

The parent counts the nested batch as one job. It waits for the nested batch to finish, and if anything in the nested
batch fails, the parent counts one failure.

A nested batch's id is its parent's id, a dot and its own id. For example, `Batch.new(bid: "rows", parent: "import")`
has the id `import.rows`. Its own id can't contain a dot. If you don't pass `bid:`, the own id is random. The web UI
shows a nested batch on its parent's page.

When a job is retried, it creates its nested batch again. If it passes the same `bid:` each time, the nested batch is
added to its parent only once, so the parent doesn't wait for it twice.

## Holding a batch open

`hold` keeps a batch open even with no jobs in it, so you can add jobs or nested batches over time. `release` lets the
batch finish once everything added to it has finished. Each counts only once, however often you call it:

```ruby
batch = Cosmo::Batch.new(bid: "nightly")
batch.hold
# ... later, from any process
Cosmo::Batch.find("nightly").release
```

Don't use `hold` and `jobs(retriable: true)` on the same batch.

## Fanning out from a job: `fan_out`

A job that enqueues other jobs usually finishes right away, while those jobs are still running. If the job is in a
batch, that batch can then finish too early. `fan_out` fixes this: the jobs enqueued in its block join a batch nested
in the job's batch, so the job's batch waits for them too.

```ruby
class ImportOrdersJob
  include Cosmo::Job

  def perform(account_id)
    fan_out do
      order_pages(account_id).each { |page| ImportPageJob.set(jid: "#{jid}-#{page}").perform_async(account_id, page) }
    end
  end
end
```

- The nested batch's id comes from the job's jid. If Cosmo generated the jid, it uses its first 16 characters. If you
  set your own jid, it uses the whole jid. Either way, a retried job reopens the same nested batch instead of adding a
  second one.
- A retry runs the block again, so give the jobs fixed ids, as with `retriable: true`. Otherwise the retry enqueues
  them twice.
- In a job that isn't in any batch, `fan_out` creates a batch of its own. It returns that batch, so you can add
  callbacks with `on`.

To run groups of jobs in a set order, where each group waits for everything the groups before it fanned out, see
[Workflows](10-workflows.md), or [Chains](11-chains.md) for groups in a line.

## Notes

- Cosmo deletes a batch's tracking data (pending counts, callbacks, results) after `config.batches.expiry`, 3 days by
  default. Set it in `Cosmo.configure`.
- The web UI's **Batches** page lists open and finished batches live, with their pending, succeeded and failed counts.
- Only `Cosmo::Job` jobs can join a batch. Jobs sent through the ActiveJob adapter can't yet (see
  [Active Job](18-active-job.md)).
