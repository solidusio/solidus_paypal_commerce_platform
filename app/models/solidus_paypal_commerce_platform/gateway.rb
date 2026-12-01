# frozen_string_literal: true

module SolidusPaypalCommercePlatform
  class Gateway
    include PayPalCheckoutSdk::Orders
    include PayPalCheckoutSdk::Payments

    def initialize(options)
      # Cannot use kwargs because of how the Gateway is initialized by Solidus.
      @client = Client.new(
        test_mode: options.fetch(:test_mode, nil),
        client_id: options.fetch(:client_id),
        client_secret: options.fetch(:client_secret),
      )
      @options = options
    end

    def purchase(money, source, options)
      refusal = refuse_insufficient_approval(money, source, options)
      return refusal if refusal

      request = OrdersCaptureRequest.new(source.paypal_order_id)
      request.request_body(amount: { currency_code: options[:currency], value: Money.new(money).dollars })

      response = @client.execute_with_response(request)
      if response.success?
        capture_id = response.params["result"].purchase_units[0].payments.captures[0].id
        source.update(capture_id: capture_id)
      end
      response
    end

    def authorize(money, source, options)
      refusal = refuse_insufficient_approval(money, source, options)
      return refusal if refusal

      request = OrdersAuthorizeRequest.new(source.paypal_order_id)

      response = @client.execute_with_response(request)
      if response.success?
        authorization_id = response.params["result"].purchase_units[0].payments.authorizations[0].id
        source.update(authorization_id: authorization_id)
      end
      response
    end

    def capture(money, _response_code, options)
      source = options[:originator].source
      request = AuthorizationsCaptureRequest.new(source.authorization_id)
      request.request_body(amount: { currency_code: options[:currency], value: Money.new(money).dollars })

      response = capture_with_response(request)
      if response.success?
        source.update(capture_id: response.params["result"].id)
      end
      response
    end

    def credit(_money_cents, _transaction_id, options)
      refund = options[:originator]
      source = refund.payment.source
      capture_id = source.capture_id
      request = CapturesRefundRequest.new(capture_id)
      request.request_body(amount: { currency_code: refund.currency, value: refund.amount })
      message = I18n.t('success', scope: @client.i18n_scope_for(request), amount: refund.amount)

      response = @client.execute_with_response(request, success_message: message)
      source.update(refund_id: response.params["result"].id) if response.success?
      response
    end

    def void(_response_code, options)
      authorization_id = options[:originator].source.authorization_id
      request = AuthorizationsVoidRequest.new(authorization_id)

      @client.execute_with_response(request)
    end

    def create_order(order, auto_capture)
      intent = auto_capture ? "CAPTURE" : "AUTHORIZE"
      request = OrdersCreateRequest.new
      paypal_order = SolidusPaypalCommercePlatform::PaypalOrder.new(order)
      request.request_body paypal_order.to_json(intent)
      @client.execute(request)
    end

    def get_order(order_id)
      @client.execute(OrdersGetRequest.new(order_id)).result
    end

    private

    # PayPal authorizes and captures the amount the customer approved, whatever
    # amount it is sent, so it must be checked against the payment's amount.
    def refuse_insufficient_approval(money, source, options)
      request = OrdersGetRequest.new(source.paypal_order_id)
      response = @client.execute(request)
      unless response.status_code.between?(200, 299)
        return ActiveMerchant::Billing::Response.new(
          false,
          I18n.t(
            "#{@client.i18n_scope_for(request)}.failure",
            default: "Your payment was declined - please try again using a different payment method."
          )
        )
      end

      approved = response.result.purchase_units[0].amount
      approved_cents = Money.from_amount(BigDecimal(approved.value), approved.currency_code).cents
      return unless approved.currency_code != options[:currency] || approved_cents < money

      ActiveMerchant::Billing::Response.new(
        false,
        I18n.t(
          'solidus_paypal_commerce_platform.responses.insufficient_approval',
          default: "The amount approved with PayPal doesn't cover this payment - please pay with PayPal again."
        )
      )
    end

    def capture_with_response(request, success_message: nil, failure_message: nil)
      response = @client.execute(request)
      if response.result&.status == "PENDING"
        ActiveMerchant::Billing::Response.new(
          false,
          "Payment is awaiting processing on PayPal's side"
        )
      else
        i18n_scope = @client.i18n_scope_for(request)
        @client.wrap_response(
          response,
          success_message: success_message || I18n.t("#{i18n_scope}.success", default: nil),
          failure_message: failure_message || I18n.t("#{i18n_scope}.failure", default: nil)
        )
      end
    end
  end
end
