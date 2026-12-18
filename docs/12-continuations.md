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
[CLI](20-cli.md)). The checkpoints are:

- before each step except the first,
- `set!`, `advance!` and `checkpoint!`.

At a checkpoint the run ends quietly. Cosmo publishes the job again with its progress, and another worker resumes it
right away. A job that never reaches a checkpoint runs to the end, or until the shutdown times out.

There is no time budget: a job running on a busy worker isn't stopped just because it has run for a long time.

When a job stops, nothing after the checkpoint runs. Not the rest of the step, not the next steps, and not the code
after the last step. If something has to happen after all the steps, put it in the last step.

`ensure` blocks still run, so your cleanup code works as usual.

Your `rescue` can't catch the stop, not even `rescue Exception`. Cosmo stops the job with Ruby's `throw`, and `rescue`
never sees a `throw`. So it's fine to rescue errors inside a step:

```ruby
def import(step)
  @account.orders.where("id > ?", step.cursor).order(:id).each do |order|
    order.import!
    step.set!(order.id)
  rescue ImportError => e
    logger.warn(e.message)    # doesn't catch the stop
  end
end
```

Call `set!`, `advance!` and `checkpoint!` only from the job's own thread. If you call them from a thread or fiber you
started yourself, they raise `UncaughtThrowError` there, and the job doesn't stop.

## Waiting

A step can make the job wait: for a time, for a signal, or for jobs it enqueued. While a job waits, it holds no
worker thread. Cosmo saves the job with its progress and publishes it again when the wait is over. The job then
resumes, as the same job, with the same jid, in the same batch.

Waiting doesn't count as a resumption.

The web UI's **Jobs** page has a **Waiting** tab. It lists each waiting job with its step and what it waits for. From
there you can send the signal a job awaits (with no data), resume a job right away, or cancel it. A cancelled job never
runs again, and its batch counts it as failed.

### Start with plain jobs

Most of the time you don't need to wait in a step. A job that enqueues the next one does the same, and is simpler:

```ruby
class WelcomeJob
  include Cosmo::Job

  def perform(user_id)
    UserMailer.welcome(user_id).deliver_later
    TipsJob.perform_in(3.days, user_id)
  end
end
```

Use plain jobs, `perform_async` and `perform_in`, by default. Reach for waiting steps only when plain jobs get hard:

- **Waiting for something outside, with a timeout.** With plain jobs you need a column for the state, a webhook that
  enqueues the next job, a delayed job that handles the timeout, and a lock so the two don't both go ahead. `await`
  does all of that, and keeps a signal that arrives early.
- **Waiting for jobs you fanned out, and the jobs they enqueue.** A plain job can't tell when the last of them has
  finished. `fan_out` in a step waits for all of them before the next step.
- **Keeping a batch open.** A job enqueued with `perform_in` isn't part of its parent's batch, so the batch finishes
  early. A waiting step is the same job, so the batch waits for it.
- **A long flow with values to carry.** Many steps that pass values along read better as steps in one `perform` with
  `ctx` than as a row of job classes that each enqueue the next.

### Waiting for a time

Give a step `in:` (seconds, or an `ActiveSupport::Duration`) or `at:` (a `Time`). The job waits before it runs the
step:

```ruby
def perform(user_id)
  step(:welcome) { UserMailer.welcome(user_id).deliver_later }
  step(:tips, in: 3.days) { UserMailer.tips(user_id).deliver_later }
end
```

On its own, like here, this is the `WelcomeJob` above written as steps. It pays off as part of a flow that needs
waiting for other reasons.

The wait goes through the `scheduled` stream, so scheduling must be turned on. If the job is stopped later inside
that step, it doesn't wait again when it resumes.

### Waiting for a signal

`await` waits until something outside the job sends it a signal, such as a webhook or a person clicking a button:

```ruby
def perform(order_id)
  step(:charge) { Payments.charge!(order_id) }

  step :packed do
    result = await :packed, timeout: 2.days
    if result == :timeout
      Ops.escalate!(order_id)
      halt!
    end
    ctx[:tracking] = result[:tracking]
  end

  step(:notify) { OrderMailer.shipped(order_id, ctx[:tracking]).deliver_later }
end
```

Somewhere else, send the signal with the job's jid:

```ruby
Cosmo::Continuable.signal(jid, :packed, tracking: "1Z999AA10123456784")
```

`await` returns the data sent with the signal, as a hash with symbol keys. With `timeout:` (in seconds) it returns
`:timeout` if no signal came in time.

Without `timeout:`, `await` still doesn't wait forever: after `config.waits.max_wait`, 30 days by default, it returns
`:timeout` too. So always handle `:timeout`. Set `max_wait` to `nil` to wait with no limit.

When the signal arrives, the job resumes in the same step, and the step runs again from its first line. So code above
`await` in that step runs twice. Don't put side effects there, like sending an email or charging a card. Put them in
an earlier step, or after `await`.

A few more rules:

- `await` works only inside a step.
- A signal sent before the job reaches `await` isn't lost. Cosmo keeps it, and `await` returns it right away.
- A signal no job reads is deleted after `config.waits.signal_ttl`, 30 days by default, so signals sent to a job
  that's gone don't pile up. Set it to `nil` to keep them.
- Each signal is used once. When the step that received it finishes, Cosmo deletes it. A later `await` of the same
  name waits for a new signal.
- `signal` returns true when this call woke the job, and false when it only stored the signal. False doesn't mean
  the job missed it: the job may be reaching its `await` at that moment and wake itself with the stored signal.
- A signal's name is letters, digits, `-` and `_`. Its data must be JSON values.

### Waiting for jobs a step fans out

Inside a step, `fan_out` waits. The step runs to its end. Then the job waits until every job the step fanned out has
finished, including the jobs those jobs fan out. Only then does the next step run:

```ruby
def perform(order_id)
  step :reserve do
    fan_out do
      Order.find(order_id).items.each { |i| ReserveStockJob.set(jid: "#{jid}-#{i.id}").perform_async(i.id) }
    end
  end

  step(:ship) { Shipping.create!(order_id) }
end
```

Each step gets its own batch, `<jid>-<step>`, nested in the job's batch if it has one. A step can call `fan_out` only
once. Give the jobs fixed jids, as above, so a step that runs again doesn't enqueue them twice. Outside a step,
`fan_out` works as usual: it doesn't wait (see [Batches](9-batches.md#fanning-out-from-a-job-fan_out)).

### How a waiting job comes back

When a job waits, Cosmo acknowledges its message and keeps a copy of the job in NATS. When the wait is over, Cosmo
publishes that copy as a new message. So:

- The job is the same job, with the same jid, but its message is new. Its delivery count starts over, while its
  failure count carries on, so `retry:` still counts every failure.
- Whatever wakes the job does this work, in its own process. `Continuable.signal` reads the waiting job, claims it
  and publishes it, a few calls to NATS. Called from a web request, those calls happen inside the request.
- If the process waking the job dies after publishing it but before cleaning up, the wake is tried again. NATS drops
  the second copy if it comes within the stream's `duplicate_window` (120 seconds by default). Later than that, the
  job runs twice. That's one more reason each step must be safe to repeat.

### Changing code while jobs wait

A waiting job keeps what it had when it started waiting: its class name, its arguments, its `stream` and `retry`
options, and the names of the steps it finished. When it comes back, it runs your new code with those. So:

- Changing a class's `options` doesn't change jobs already waiting.
- Renaming a step makes waiting jobs run it again, as Cosmo doesn't know it's done. Add steps freely, but rename one
  only when no job waits past it.
- Renaming or removing the class makes its waiting jobs fail when they come back, and once their retries are used up
  they become dead jobs. Keep the class until the **Waiting** tab shows none of its jobs.

## Keeping values between steps

`perform` runs from the top every time the job resumes, so instance variables don't survive a stop or a wait. Use
`ctx` for values that later steps need:

```ruby
step(:charge) { ctx[:charge_id] = Payments.charge!(order_id).id }
step(:receipt, in: 1.hour) { ReceiptMailer.send(ctx[:charge_id]).deliver_later }
```

`ctx` travels in the job's message, so:

- Its values must be JSON values. Use symbol keys: string keys come back as symbols after a resume.
- It can hold at most 64 KB as JSON. Store bigger data in your database and keep its id in `ctx`.

## Ending a job early

`halt!` ends the job right there. No more steps run, and the job counts as done:

```ruby
step :check do
  halt! if Order.find(order_id).cancelled?
end
```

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

`set!` first saves the cursor, then stops the job if the worker is stopping. If that happens inside a database
transaction, Rails commits the transaction. In Rails 8.1, leaving a transaction with `throw` commits it, and only an
error rolls it back.

So call `set!` last in the transaction, or after it:

```ruby
@account.orders.where("id > ?", step.cursor).order(:id).each do |order|
  Order.transaction do
    order.import!
    order.invoice!
    step.set!(order.id)    # last, so a stop here keeps the whole order
  end
end
```

If `set!` sat between `import!` and `invoice!`, a stop there would save the import, skip the invoice, and move the
cursor past the order. The invoice would never be made.

## Batches

A resumed or waiting job stays in its batch. It doesn't take a new place in it, and the batch finishes only once the
job finishes for good: it completes, or it's dead-lettered or dropped.

A batch is kept for `config.batches.expiry`, 3 days by default, and a waiting job doesn't extend that. If a job in a
batch waits longer, for example with `in: 7.days` or an `await` with no timeout, its batch is gone by the time it
comes back. The job still runs, but the batch's counts are wrong and its callbacks may never run. So keep waits in a
batch shorter than `config.batches.expiry`, or raise the expiry:

```ruby
Cosmo.configure do |config|
  config.batches.expiry = "10d"
end
```

The same holds for jobs in a chain or a workflow, as each link or node is a batch.

A job can't include `Cosmo::Continuable` together with `Cosmo::Chain` or `Cosmo::Workflow`. A chain or a workflow
runs many jobs; a continuation is one job that stops and resumes.

## Dead jobs

A job given up on is dead-lettered with its progress, but without its counts. Retrying it from the web UI resumes it
from where it stopped, with all its retries and resumptions available again.

## Running inline

`perform_sync` runs every step to the end. It never stops at a checkpoint. A job that waits can't run inline: a step
with `in:` or `at:`, an `await`, or a `fan_out` inside a step raises `Cosmo::NotImplementedError`.

## ActiveJob

Rails 8.1 has its own continuations, `ActiveJob::Continuable`, with the same steps and cursors. They work with Cosmo's
ActiveJob adapter: the adapter tells Rails when the worker is stopping, and Rails enqueues the job again with its
progress. Rails then counts resumptions itself, see its `max_resumptions` setting.
