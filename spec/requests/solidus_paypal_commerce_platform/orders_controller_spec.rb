require 'solidus_paypal_commerce_platform_spec_helper'

RSpec.describe SolidusPaypalCommercePlatform::OrdersController, type: :request do
  stub_authorization!
  let(:order) { create(:order_with_line_items) }

  describe "GET /solidus_paypal_commerce_platform/verify_total" do
    context "when the amount is correct" do
      it "passes" do
        params = {
          order_id: order.number,
          paypal_total: order.total,
          format: :json
        }

        get solidus_paypal_commerce_platform.verify_total_path, params: params

        expect(response).to have_http_status(:ok)
      end
    end

    context "when the amount is incorrect" do
      it "fails" do
        params = {
          order_id: order.number,
          paypal_total: order.total - 1,
          format: :json
        }

        get solidus_paypal_commerce_platform.verify_total_path, params: params

        expect(response).to have_http_status(:bad_request)
      end
    end
  end

  describe "CSRF protection" do
    # The test environment disables forgery protection, so enable it here.
    around do |example|
      original = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = original
    end

    let!(:store) { create(:store) }
    let(:variant) { create(:variant) }
    let(:json_body) { { order: { line_items_attributes: [{ variant_id: variant.id, quantity: 1 }] } }.to_json }

    def csrf_token
      get '/'
      response.body[/<meta name="csrf-token" content="([^"]+)"/, 1]
    end

    # Depending on the Rails version, the test environment either raises or
    # renders the error.
    def rejected?
      yield
      response.status == 422
    rescue ActionController::InvalidAuthenticityToken
      true
    end

    ['/solidus_paypal_commerce_platform/orders.json', '/solidus_paypal_commerce_platform/orders?format=json'].each do |path|
      it "rejects a cross-site form POST to #{path}" do
        form_body = "order[line_items_attributes][0][variant_id]=#{variant.id}&" \
                    "order[line_items_attributes][0][quantity]=1"

        expect {
          expect(
            rejected? {
              post path, params: form_body, headers: {
                'CONTENT_TYPE' => 'application/x-www-form-urlencoded',
                'Origin' => 'http://attacker.example'
              }
            }
          ).to be(true)
        }.not_to change(Spree::Order, :count)
      end
    end

    it "accepts a JSON POST with the token in the X-CSRF-Token header" do
      token = csrf_token

      expect {
        post '/solidus_paypal_commerce_platform/orders', params: json_body, headers: {
          'CONTENT_TYPE' => 'application/json',
          'X-CSRF-Token' => token
        }
      }.to change(Spree::Order, :count).by(1)

      expect(response).to have_http_status(:ok)
    end

    it "rejects a JSON POST without a token" do
      expect {
        expect(
          rejected? {
            post '/solidus_paypal_commerce_platform/orders', params: json_body, headers: {
              'CONTENT_TYPE' => 'application/json'
            }
          }
        ).to be(true)
      }.not_to change(Spree::Order, :count)
    end
  end
end
