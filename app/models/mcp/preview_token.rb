class Mcp::PreviewToken
  def initialize(user, purpose)
    @user = user
    @verifier = Rails.application.message_verifier("mcp/#{purpose}")
  end

  def issue(payload)
    @verifier.generate({ "user_id" => @user.id, "payload" => payload.as_json }, expires_in: 30.minutes)
  end

  def read(token)
    result = @verifier.verified(token.to_s)
    if !result || result["user_id"] != @user.id
      raise Mcp::Reconciliation::Invalid.new("preview_required", "A valid, current preview token is required.")
    end

    result.fetch("payload")
  end
end
