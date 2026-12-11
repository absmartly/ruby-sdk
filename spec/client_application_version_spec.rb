# frozen_string_literal: true

require "absmartly"

# X-Application-Version: the configured application version, sent only when it
# is a whole number of 1 to 18 digits, otherwise "0" (java-sdk Client
# applicationVersionHeader, javascript-sdk client.ts applicationVersionHeader).
RSpec.describe "Client application version" do
  def client_config(version = :unset)
    config = ClientConfig.create
    config.endpoint = "https://localhost/v1"
    config.api_key = "test-api-key"
    config.application = "website"
    config.environment = "dev"
    config.application_version = version unless version == :unset
    config
  end

  def header(version)
    Client.create(client_config(version), instance_double(DefaultHttpClient)).headers[:"X-Application-Version"]
  end

  it "sends 0 when no version is configured, as 1.4.0 did" do
    expect(Client.create(client_config, instance_double(DefaultHttpClient)).headers[:"X-Application-Version"]).to eq("0")
    expect(header(nil)).to eq("0")
  end

  it "sends a whole number of 1 to 18 digits as is" do
    {
      1_000_003 => "1000003", "1000003" => "1000003", " 42 " => "42", 0 => "0", "007" => "007",
      "999999999999999999" => "999999999999999999", 999_999_999_999_999_999 => "999999999999999999",
      3.0 => "3",
      # JavaScript's String(2 ** 56) is "72057594037927940".
      2.0**56 => "72057594037927940"
    }.each { |version, sent| expect(header(version)).to eq(sent), version.inspect }
  end

  it "sends 0 for anything else" do
    ["2.4.1", "1.0", "", "   ", "-1", -1, "+1", "1e3", "12a", "1_000", "١", "1\n2",
     "1000000000000000000", 1_000_000_000_000_000_000, 1.5, -2.0, Float::NAN, Float::INFINITY,
     :"123", ["1"], { v: 1 }, true, "12".encode("UTF-16LE"), "12a".encode("UTF-16LE"),
     "1\xFF".dup.force_encoding("UTF-8")].each do |version|
      expect(header(version)).to eq("0"), version.inspect
    end
  end

  it "sends the header on both the context fetch and the publish" do
    http_client = instance_double(DefaultHttpClient)
    client = Client.create(client_config("1000003"), http_client)
    seen = []
    response = OpenStruct.new(success?: true, body: '{"experiments":[]}', status: 200)
    allow(http_client).to receive(:get) { |_url, _query, headers| seen << headers[:"X-Application-Version"]; response }
    allow(http_client).to receive(:put) { |_url, _query, headers, _body| seen << headers[:"X-Application-Version"]; response }
    client.context_data
    event = PublishEvent.new
    event.hashed = true
    event.published_at = 1
    event.units = []
    client.publish(event)
    expect(seen).to eq(%w[1000003 1000003])
  end

  it "is configurable through every client entry point" do
    sdk = ABSmartly.new("https://localhost/v1", api_key: "k", application: "website", environment: "dev",
                                                application_version: 1_000_003)
    expect(sdk.client.headers[:"X-Application-Version"]).to eq("1000003")
    expect(sdk.client.application_version).to eq("1000003")

    props = { "absmartly.endpoint": "https://localhost/v1", "absmartly.environment": "dev",
              "absmartly.apikey": "k", "absmartly.application": "website",
              "absmartly.application_version": "77" }
    config = ClientConfig.create_from_properties(props, "absmartly.")
    expect(config.application_version).to eq("77")
    expect(Client.create(config, instance_double(DefaultHttpClient)).headers[:"X-Application-Version"]).to eq("77")

    keyword = ClientConfig.new(endpoint: "https://localhost/v1", environment: "dev", application: "website",
                               api_key: "k", application_version: "88")
    expect(Client.create(keyword, instance_double(DefaultHttpClient)).headers[:"X-Application-Version"]).to eq("88")

    Absmartly.configure_client do |c|
      c.endpoint = "https://localhost/v1"
      c.api_key = "k"
      c.application = "website"
      c.environment = "dev"
      c.application_version = "99"
    end
    expect(Absmartly.send(:client_config).application_version).to eq("99")
  ensure
    Absmartly.application_version = nil
  end

  # A config object written for 1.4.0 has no application_version reader.
  it "accepts a client config without an application_version reader" do
    legacy = Struct.new(:endpoint, :api_key, :application, :environment, :context_data_deserializer,
                        :context_event_serializer, :executor)
                   .new("https://localhost/v1", "k", "website", "dev", nil, nil, nil)
    expect(Client.new(legacy, instance_double(DefaultHttpClient)).headers[:"X-Application-Version"]).to eq("0")
  end

  it "is accepted as a keyword option of ABSmartly.new" do
    expect(ABSmartly::OPTIONS).to include(:application_version)
    expect { ABSmartly.new("https://localhost/v1", api_key: "k", application: "website", environment: "dev",
                                                   application_version: "2.4.1") }.not_to raise_error
  end

  # Only the header carries it: audiences and rule conditions never see an app_version or
  # application_version attribute, and nothing is added to the published attributes.
  it "is not an audience attribute" do
    sdk = ABSmartly.new("https://localhost/v1", api_key: "k", application: "website", environment: "dev",
                                                application_version: 1_000_003)
    json = '{"experiments":[]}'
    data = DefaultContextDataDeserializer.new.deserialize(json, 0, json.length)
    context = sdk.create_context_with(ContextConfig.create, Absmartly::ContextDataResult.new(data))
    keys = context.send(:evaluator_attributes).keys.map(&:to_s)
    expect(keys).not_to include("app_version", "application_version")
    expect(context.get_attributes).to eq({})
  end
end
