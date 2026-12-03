require 'solidus_paypal_commerce_platform_spec_helper'

RSpec.describe SolidusPaypalCommercePlatform::PaymentMethod, type: :model do
  let(:paypal_payment_method) { create(:paypal_payment_method) }
  let(:payment) { create(:payment) }
  let(:completed_payment) { create(:payment, :completed) }
  let(:response) { Struct(status_code: status_code, result: result, headers: headers) }
  let(:status_code) { 201 }
  let(:result) { nil }
  let(:headers) { {} }

  def Struct(data) # rubocop:disable Naming/MethodName
    Struct.new(*data.keys, keyword_init: true).new(data)
  end

  before { allow_any_instance_of(PayPal::PayPalHttpClient).to receive(:execute) { response } }

  describe 'preferences' do
    context 'with paypal_button_color' do
      before do
        paypal_payment_method.preferences.update(paypal_button_color: 'gold')
        paypal_payment_method.save
      end

      it 'cannot be gold when Venmo standalone is enabled' do
        expect(paypal_payment_method).to be_valid

        paypal_payment_method.preferences.update(venmo_standalone: 'enabled')
        expect(paypal_payment_method).to be_invalid
        expect(paypal_payment_method.errors[:preferred_paypal_button_color])
          .to include(I18n.t("solidus_paypal_commerce_platform.payment_method.gold_button_message"))

        paypal_payment_method.preferences.update(venmo_standalone: 'only render standalone')
        expect(paypal_payment_method).to be_invalid
      end
    end
  end

  shared_examples "refusing insufficient PayPal approvals" do |request|
    let(:source) { paypal_payment_method.payment_source_class.create(paypal_order_id: SecureRandom.hex(8)) }
    let(:request_class) { SolidusPaypalCommercePlatform::Gateway.const_get(request) }

    def refuse_to(action, money: 1000)
      response = paypal_payment_method.public_send(action, money, source, currency: "USD")

      expect(response).not_to be_success
      expect(request_class).not_to have_received(:new)
      response.message
    end

    before { allow(request_class).to receive(:new).and_call_original }

    it "refuses when PayPal approved less than the amount" do
      expect(refuse_to(action, money: 1001))
        .to eq(I18n.t("solidus_paypal_commerce_platform.responses.insufficient_approval"))
    end

    context "when PayPal approved another currency" do
      let(:approved_currency) { "MXN" }

      it "refuses" do
        expect(refuse_to(action))
          .to eq(I18n.t("solidus_paypal_commerce_platform.responses.insufficient_approval"))
      end
    end

    context "when the PayPal order can't be fetched" do
      let(:response) { SolidusPaypalCommercePlatform::Client::Response.new(status_code: 422, error: Struct(name: "RESOURCE_NOT_FOUND")) }

      it "refuses" do
        expect(refuse_to(action)).to start_with("Your payment was declined")
      end
    end
  end

  shared_examples "refusing unconfirmed PayPal settlements" do
    let(:unsettled) { I18n.t("solidus_paypal_commerce_platform.responses.unsettled_payment") }

    context "when PayPal reports the settlement is not complete" do
      let(:settlement_status) { "PENDING" }

      it "refuses and does not record the settlement" do
        response = paypal_payment_method.public_send(action, 1000, source, currency: "USD")
        expect(response).not_to be_success
        expect(response.message).to eq(unsettled)
        expect(source).to have_attributes(capture_id: nil, authorization_id: nil)
      end
    end

    context "when PayPal settled less than the payment" do
      let(:settled_value) { "5.00" }

      it "refuses" do
        response = paypal_payment_method.public_send(action, 1000, source, currency: "USD")
        expect(response).not_to be_success
        expect(response.message).to eq(unsettled)
      end
    end

    context "when PayPal settled in another currency" do
      let(:settled_currency) { "MXN" }

      it "refuses" do
        response = paypal_payment_method.public_send(action, 1000, source, currency: "USD")
        expect(response).not_to be_success
        expect(response.message).to eq(unsettled)
      end
    end
  end

  describe "#purchase" do
    let(:merchant_id) { SecureRandom.hex(6) }
    let(:payee_merchant_id) { merchant_id }
    let(:result) { Struct(purchase_units: [Struct(payee: Struct(merchant_id: payee_merchant_id), payments: payments, amount: approved_amount)]) }
    let(:payments) { Struct(captures: [Struct(id: SecureRandom.hex(4), status: settlement_status, amount: settled_amount)]) }
    let(:approved_amount) { Struct(value: "10.00", currency_code: approved_currency) }
    let(:approved_currency) { "USD" }
    let(:settlement_status) { "COMPLETED" }
    let(:settled_amount) { Struct(value: settled_value, currency_code: settled_currency) }
    let(:settled_value) { "10.00" }
    let(:settled_currency) { "USD" }
    let(:source) { paypal_payment_method.payment_source_class.create(paypal_order_id: SecureRandom.hex(8)) }
    let(:action) { :purchase }

    before { paypal_payment_method.update!(preferred_merchant_id: merchant_id) }

    it "sends a purchase request to paypal" do
      paypal_order_id = SecureRandom.hex(8)
      source = paypal_payment_method.payment_source_class.create(paypal_order_id: paypal_order_id)
      expect_request(:OrdersCaptureRequest).to receive(:new).with(paypal_order_id).and_call_original
      paypal_payment_method.purchase(1000, source, currency: "USD")
    end

    it "records the capture when PayPal confirms it" do
      expect(paypal_payment_method.purchase(1000, source, currency: "USD")).to be_success
      expect(source.capture_id).to be_present
    end

    it "allows approvals for more than the amount" do
      expect(paypal_payment_method.purchase(900, source, currency: "USD")).to be_success
    end

    it_behaves_like "refusing insufficient PayPal approvals", :OrdersCaptureRequest
    it_behaves_like "refusing unconfirmed PayPal settlements"

    context "when the approved order pays a different merchant" do
      let(:payee_merchant_id) { "a-different-merchant" }

      it "refuses the payment without capturing" do
        source = paypal_payment_method.payment_source_class.create(paypal_order_id: SecureRandom.hex(8))
        expect_request(:OrdersCaptureRequest).not_to receive(:new)
        expect(paypal_payment_method.purchase(1000, source, currency: "USD").success?).to be(false)
      end
    end

    context "when no merchant is configured" do
      before { paypal_payment_method.update!(preferred_merchant_id: nil) }

      it "does not verify the payee and captures as before" do
        paypal_order_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(paypal_order_id: paypal_order_id)
        expect_request(:OrdersCaptureRequest).to receive(:new).with(paypal_order_id).and_call_original
        expect(paypal_payment_method.purchase(1000, source, currency: "USD").success?).to be(true)
      end
    end
  end

  describe "#authorize" do
    let(:merchant_id) { SecureRandom.hex(6) }
    let(:payee_merchant_id) { merchant_id }
    let(:result) { Struct(purchase_units: [Struct(payee: Struct(merchant_id: payee_merchant_id), payments: payments, amount: approved_amount)]) }
    let(:payments) { Struct(authorizations: [Struct(id: SecureRandom.hex(4), status: settlement_status, amount: settled_amount)]) }
    let(:approved_amount) { Struct(value: "10.00", currency_code: approved_currency) }
    let(:approved_currency) { "USD" }
    let(:settlement_status) { "CREATED" }
    let(:settled_amount) { Struct(value: settled_value, currency_code: settled_currency) }
    let(:settled_value) { "10.00" }
    let(:settled_currency) { "USD" }
    let(:source) { paypal_payment_method.payment_source_class.create(paypal_order_id: SecureRandom.hex(8)) }
    let(:action) { :authorize }

    before { paypal_payment_method.update!(preferred_merchant_id: merchant_id) }

    it "sends an authorize request to paypal" do
      paypal_order_id = SecureRandom.hex(8)
      source = paypal_payment_method.payment_source_class.create(paypal_order_id: paypal_order_id)
      expect_request(:OrdersAuthorizeRequest).to receive(:new).with(paypal_order_id)
      paypal_payment_method.authorize(1000, source, currency: "USD")
    end

    it "records the authorization when PayPal confirms it" do
      expect(paypal_payment_method.authorize(1000, source, currency: "USD")).to be_success
      expect(source.authorization_id).to be_present
    end

    it "allows approvals for more than the amount" do
      expect(paypal_payment_method.authorize(900, source, currency: "USD")).to be_success
    end

    it_behaves_like "refusing insufficient PayPal approvals", :OrdersAuthorizeRequest
    it_behaves_like "refusing unconfirmed PayPal settlements"

    context "when the approved order pays a different merchant" do
      let(:payee_merchant_id) { "a-different-merchant" }

      it "refuses the payment without authorizing" do
        source = paypal_payment_method.payment_source_class.create(paypal_order_id: SecureRandom.hex(8))
        expect_request(:OrdersAuthorizeRequest).not_to receive(:new)
        expect(paypal_payment_method.authorize(1000, source, currency: "USD").success?).to be(false)
      end
    end

    context "when no merchant is configured" do
      before { paypal_payment_method.update!(preferred_merchant_id: nil) }

      it "does not verify the payee and authorizes as before" do
        paypal_order_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(paypal_order_id: paypal_order_id)
        expect_request(:OrdersAuthorizeRequest).to receive(:new).with(paypal_order_id).and_call_original
        expect(paypal_payment_method.authorize(1000, source, currency: "USD").success?).to be(true)
      end
    end
  end

  describe "#capture" do
    let(:result) { Struct(id: SecureRandom.hex(4), status: status) }

    context "when payment COMPLETED" do
      let(:status) { "COMPLETED" }

      it "sends a capture request to paypal" do
        authorization_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(authorization_id: authorization_id)
        payment.source = source
        expect_request(:AuthorizationsCaptureRequest).to receive(:new).with(authorization_id).and_call_original
        billing_response = paypal_payment_method.capture(1000, {}, originator: payment)
        expect(billing_response.message).to eq("Authorization captured")
      end
    end

    context "when payment PENDING" do
      let(:status) { "PENDING" }

      it "sends a capture request to paypal" do
        authorization_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(authorization_id: authorization_id)
        payment.source = source
        expect_request(:AuthorizationsCaptureRequest).to receive(:new).with(authorization_id).and_call_original
        billing_response = paypal_payment_method.capture(1000, {}, originator: payment)
        expect(billing_response.message).to eq("Payment is awaiting processing on PayPal's side")
      end
    end
  end

  describe "#void" do
    it "sends a void request to paypal" do
      authorization_id = SecureRandom.hex(8)
      source = paypal_payment_method.payment_source_class.create(authorization_id: authorization_id)
      payment.source = source
      expect_request(:AuthorizationsVoidRequest).to receive(:new).with(authorization_id)
      paypal_payment_method.void(nil, originator: payment)
    end
  end

  describe "#try_void" do
    context "when the payment is already captured" do
      let(:status_code) { 500 }

      it "returns false" do
        authorization_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(authorization_id: authorization_id)
        payment.source = source

        expect(paypal_payment_method.try_void(payment)).to be_falsey
      end
    end

    context "when the payment is not yet captured" do
      let(:status_code) { 204 }

      it "returns the success response" do
        authorization_id = SecureRandom.hex(8)
        source = paypal_payment_method.payment_source_class.create(authorization_id: authorization_id)
        payment.source = source

        expect(paypal_payment_method.try_void(payment)).to be_success
      end
    end
  end

  describe "#credit" do
    let(:result) { Struct(id: SecureRandom.hex(4)) }

    it "sends a refund request to paypal" do
      capture_id = SecureRandom.hex(4)
      source = paypal_payment_method.payment_source_class.create(capture_id: capture_id)
      completed_payment.source = source
      expect_request(:CapturesRefundRequest).to receive(:new).with(capture_id).and_call_original
      paypal_payment_method.credit(1000, {}, originator: completed_payment.refunds.new(amount: 12))
      expect(source.refund_id).not_to be_blank
    end
  end

  describe '.javascript_sdk_url' do
    subject(:url) { URI(paypal_payment_method.javascript_sdk_url(order: order)) }

    let(:order) { build_stubbed(:order) }

    context 'when checkout_steps include "confirm"' do
      it 'sets autocommit' do
        expect(url.query.split("&")).to include("commit=false")
      end
    end

    context 'when checkout_steps does not include "confirm"' do
      it 'disables autocommit' do
        allow(order).to receive(:checkout_steps).and_return([:address, :delivery, :payment])
        expect(url.query.split("&")).to include("commit=true")
      end
    end

    context 'when autocapture value is true' do
      it 'sets the intent to capture' do
        paypal_payment_method.update(auto_capture: true)

        expect(url.query.split("&")).to include("intent=capture")
      end
    end

    context 'when autocapture value is false' do
      it 'sets the intent to capture' do
        paypal_payment_method.update(auto_capture: false)

        expect(url.query.split("&")).to include("intent=authorize")
      end
    end

    context 'when autocapture value is nil' do
      it 'sets the intent to the global auto_capture value' do
        paypal_payment_method.update(auto_capture: nil)
        stub_spree_preferences(auto_capture: true)

        expect(url.query.split("&")).to include("intent=capture")
      end
    end

    context 'when messaging is turned on' do
      it 'includes messaging component' do
        paypal_payment_method.preferences.update(display_credit_messaging: true)
        expect(url.query.split("&")).to include("components=buttons%2Cmessages")
      end
    end

    context 'when messaging is turned off' do
      it 'only includes buttons components' do
        paypal_payment_method.preferences.update(display_credit_messaging: false)
        expect(url.query.split("&")).not_to include("messages")
        expect(url.query.split("&")).to include("components=buttons")
      end
    end

    context 'when venmo_standalone is "only render standalone"' do
      before { paypal_payment_method.preferences.update(venmo_standalone: 'only render standalone') }

      it 'includes "enable-funding=venmo" as a parameter' do
        expect(url.query.split('&')).to include('enable-funding=venmo')
      end
    end

    context 'when venmo_standalone is "enabled"' do
      before { paypal_payment_method.preferences.update(venmo_standalone: 'enabled') }

      it 'includes "enable-funding=venmo" as a parameter' do
        expect(url.query.split('&')).to include('enable-funding=venmo')
      end
    end

    context 'when venmo_standalone is "disabled"' do
      before { paypal_payment_method.preferences.update(venmo_standalone: 'disabled') }

      it 'does not include the "enable-funding" parameter' do
        expect(url.query.split('&')).not_to include(match 'enable-funding')
      end
    end

    context 'when force_buyer_country is an empty string' do
      it 'does not include the "buyer-country" parameter' do
        expect(url.query.split('&')).not_to include(match 'buyer-country')
      end
    end

    context 'when force_buyer_country is "US"' do
      before { paypal_payment_method.preferences.update(force_buyer_country: 'US') }

      it 'includes "buyer-country=US" as a parameter' do
        expect(url.query.split('&')).to include('buyer-country=US')
      end
    end

    context 'when force_buyer_country is "US" but the environment is production' do
      before {
        allow(Rails.env).to receive(:production?).and_return(true)
        paypal_payment_method.preferences.update(force_buyer_country: 'US')
      }

      it 'includes "buyer-country=US" as a parameter' do
        expect(url.query.split('&')).not_to include(match 'buyer-country')
      end
    end
  end

  private

  def expect_request(name)
    expect(SolidusPaypalCommercePlatform::Gateway.const_get(name))
  end
end
