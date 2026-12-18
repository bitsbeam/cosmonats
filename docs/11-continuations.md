# Continuations

A continuation lets a long job stop partway and later pick up where it stopped. When a worker shuts down or goes
quiet, for example during a deploy, the job doesn't have to start over or hold up the deploy. It saves how far it got,
and another worker resumes it as the same job, with the same jid, in the same batch.

```ruby
class ImportOrdersJob
  include Cosmo::Job
  include Cosmo::Continuable

  def perform(account_id)
    @account = Account.find(account_id)

    step :download
    step :import, start: 0
    step :notify
  end

  def download
    @account.download_files
  end

  def import(step)
    @account.orders.where("id > ?", step.cursor).order(:id).each do |order|
      order.import!
      step.set!(order.id)
    end
  end

  def notify
    ImportMailer.finished(@account).deliver_later
  end
end
```

This job downloads files, imports orders one by one, then sends a notification. If the worker stops in the middle of
the import, the job resumes at the next order. The download doesn't run again.

## Steps

Add `include Cosmo::Continuable` to a job, next to `include Cosmo::Job`. It gives the job a `step` method.

`perform` is split into steps. Each step has a name, unique within the job. When the job resumes, the steps it
finished are skipped, and the step it stopped in runs again from where it got to.

`step` takes:

- `name`, a symbol unique within the job. It names the step in the job's saved progress.
- `start:`, optional, the step's first cursor (see [Cursors](#cursors)). It's `nil` by default.
- a block, optional. Without one, the step calls the job's method with the same name.

A step's method takes no argument, or one: the step, to read and save its cursor. A method that takes more raises
`Cosmo::ArgumentError`:

```ruby
def perform(account_id)
  @account = Account.find(account_id)

  step :download            # calls download
  step :import, start: 0    # calls import(step), step.cursor starts at 0
end

def download
  @account.download_files
end

def import(step)
  @account.orders.where("id > ?", step.cursor).order(:id).each do |order|
    order.import!
    step.set!(order.id)
  end
end
```

A block works the same way: it can ignore the step, or take it as its argument. The block runs inside `perform`, so it
can use `perform`'s arguments directly:

```ruby
def perform(account_id)
  account = Account.find(account_id)

  step(:download) { account.download_files }

  step :import, start: 0 do |step|
    account.orders.where("id > ?", step.cursor).order(:id).each do |order|
      order.import!
      step.set!(order.id)
    end
  end
end
```

Steps run in the order `perform` reaches them. If you change a job's steps while some of its jobs are waiting to
resume, a resumed job that meets a step other than the one it stopped in raises `Cosmo::InvalidStepError`.

## Cursors

A step that walks through a list keeps a cursor: how far it got. The step given to a step's method or block has these
methods:

- `step.cursor` is where the step got to: its `start:` value at first, then the last value given to `set!`.
- `step.set!(value)` saves a new cursor, such as the id of the last record done.
- `step.advance!` moves the cursor one further (`cursor + 1`), and `step.advance!(from: id)` sets it one past `id`.
- `step.checkpoint!` gives the job a chance to stop, without moving the cursor.
- `step.resumed?` is true when an earlier run stopped in this step.

The cursor travels in the job's message as JSON, so it must be a JSON value: a number, a string, an array or a hash.
A symbol or a time comes back as a string.

## When a job stops

A job stops only at a checkpoint, and only while its worker is shutting down or quiet (`TSTP` or `USR1`, see
[CLI](19-cli.md)). The checkpoints are:

- before each step except the first,
- `set!`, `advance!` and `checkpoint!`.

At a checkpoint the run ends quietly. Cosmo publishes the job again with its progress, and another worker resumes it
right away. A job that never reaches a checkpoint runs to the end, or until the shutdown times out.

There is no time budget: a job running on a busy worker isn't stopped just because it has run for a long time.

When a job stops, the rest of its `perform` doesn't run:

- The code after the checkpoint is skipped: the rest of the step, the later steps, and anything after the last step.
  Work that must run once all the steps are done belongs in the last step.
- `ensure` blocks still run, so cleanup happens as usual.
- A `rescue` in your code can't catch the stop, not even `rescue Exception`. Cosmo stops the job with Ruby's `throw`,
  which skips every `rescue`, so a step that rescues its errors still stops when it should:

  ```ruby
  def import(step)
    @account.orders.where("id > ?", step.cursor).order(:id).each do |order|
      order.import!
      step.set!(order.id)
    rescue ImportError => e
      logger.warn(e.message)    # never catches the stop
    end
  end
  ```

Call `set!`, `advance!` and `checkpoint!` in the thread that runs the job. Called in a thread or fiber you started
inside the step, they raise `UncaughtThrowError` there instead of stopping the job.

## Errors and retries

What happens after an error depends on whether the job made progress in that run, meaning it finished a step or moved
a cursor:

| What happened                      | What Cosmo does                                  | Counted as   |
|------------------------------------|--------------------------------------------------|--------------|
| Error before any progress          | Retries the job as usual, with the usual backoff | a failure    |
| Error after progress               | Resumes it with its progress after 5 seconds     | a resumption |
| The worker stopped at a checkpoint | Resumes it with its progress right away          | a resumption |
| The shutdown timed out             | Retries the job from the progress it saved last  | a failure    |
| `limit: { duration: }` ran out     | Retries the job from the progress it saved last  | a failure    |

Failures add up over the whole job. With `retry: 5`, the job is given up on after 5 failures in total, even if it
resumed many times in between. `attempt` and the `retry_in` handler count the same way.

Resumptions have a limit too: `resumptions:`, 100 by default. A job resumed more often than that goes to the dead
letter queue with `Cosmo::ResumeLimitError`, so a job that keeps failing a little further on doesn't loop forever.
Set it per job class for jobs that are expected to resume often:

```ruby
options resumptions: 500
```

A job only saves its progress when it stops. When the shutdown times out, or the job's duration limit runs out, the
work since the last save is lost and runs again. A step that always needs longer than the duration limit never
finishes.

The 5-second wait after an error goes through the `scheduled` stream. With scheduling turned off, the job resumes right
away.

## Steps must be safe to repeat

Some work may run twice:

- the work between the last checkpoint and an error or a timeout,
- a step that was stopped before it saved its cursor,
- the run, if the worker dies right after publishing the resumed job but before it acknowledges the old one. Both
  copies then run.

Save the cursor right after each piece of work, and make each piece safe to repeat, for example with an upsert.

## Transactions

`set!` saves the cursor first and only then checks whether the job should stop. When it stops the job inside a
database transaction, the transaction block ends early, and ActiveRecord commits it: in Rails 8.1, a block left by
`throw` commits, only an error rolls back. So make `set!` the last call in the transaction, or call it after the
transaction:

```ruby
@account.orders.where("id > ?", step.cursor).order(:id).each do |order|
  Order.transaction do
    order.import!
    order.invoice!
    step.set!(order.id)    # last: the order is either fully done and saved, or not done at all
  end
end
```

With `set!` in the middle, between `import!` and `invoice!`, a stop there commits the import, skips the invoice, and
moves the cursor past the order, so the invoice is never made.

## Batches

A resumed job stays in its batch. It doesn't take a new place in it, and the batch finishes only once the job finishes
for good: it completes, or it's dead-lettered or dropped.

A job can't include both `Cosmo::Chain` and `Cosmo::Continuable`. A chain runs many jobs one after another; a
continuation is one job that stops and resumes.

## Dead jobs

A job given up on is dead-lettered with its progress, but without its counts. Retrying it from the web UI resumes it
from where it stopped, with all its retries and resumptions available again.

## Running inline

`perform_sync` runs every step to the end. It never stops at a checkpoint.

## ActiveJob

Rails 8.1 has its own continuations, `ActiveJob::Continuable`, with the same steps and cursors. They work with Cosmo's
ActiveJob adapter: the adapter tells Rails when the worker is stopping, and Rails enqueues the job again with its
progress. Rails then counts resumptions itself, see its `max_resumptions` setting.
