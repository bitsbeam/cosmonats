# frozen_string_literal: true

require "rack/mock"

RSpec.describe "Web crons" do
  let(:app) { Cosmo::Web }
  let(:htmx) { { "HTTP_HX_REQUEST" => "true" } }
  let(:cron) { Cosmo::API::Cron.instance }

  before do
    Cosmo::Config.load("spec/support/cosmo.yml")
    create_streams(Cosmo::Config.dig(:setup, :jobs))
    Cosmo::Services.setup!
    Cosmo::Web::Cache.instance.clear
    cron.sync!({ nightly: { class: "NightlyReportJob", stream: "default", schedule: "@daily" } })
    cron.upsert!(class_name: "ReminderJob", stream: "default", schedule: "@hourly", args: [7], name: "reminder_7")
  end

  def request(method, path, headers = {})
    status, _, body = app.call(Rack::MockRequest.env_for(path, { method: method }.merge(headers)))
    [status, body.each.to_a.join]
  end

  it "lists static and dynamic schedules with a count for each kind" do
    status, html = request("GET", "/crons/_table", htmx)

    expect(status).to eq(200)
    expect(html).to include("NightlyReportJob", "reminder_7", "All<span class=\"has\">2</span>",
                            "Static<span class=\"has\">1</span>", "Dynamic<span class=\"has\">1</span>")
  end

  it "lists only static schedules when asked for them" do
    html = request("GET", "/crons/_table?kind=static", htmx).last

    expect(html).to include("NightlyReportJob")
    expect(html).not_to include("reminder_7")
  end

  it "lists only dynamic schedules when asked for them" do
    html = request("GET", "/crons/_table?kind=dynamic", htmx).last

    expect(html).to include("reminder_7")
    expect(html).not_to include("NightlyReportJob")
  end

  it "keeps the kind after deleting a schedule" do
    cron.upsert!(class_name: "ReminderJob", stream: "default", schedule: "@hourly", args: [8], name: "reminder_8")

    html = request("DELETE", "/crons/delete?kind=dynamic&subject=cosmo.cron.default.reminder_job.reminder_8", htmx).last

    expect(html).to include("cosmo.cron.default.reminder_job.reminder_7", "/crons/delete?kind=dynamic")
    expect(html).not_to include("NightlyReportJob", "cosmo.cron.default.reminder_job.reminder_8")
  end

  it "links All to the unfiltered page" do
    html = request("GET", "/crons/_table?kind=static", htmx).last

    expect(html).to include('href="/crons"')
  end

  it "passes the kind on to the table it loads" do
    html = request("GET", "/crons?kind=static").last

    expect(html).to include("/crons/_table?kind=static")
  end
end
