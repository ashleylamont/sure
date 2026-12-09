class Oauth::AuthorizationsController < Doorkeeper::AuthorizationsController
  before_action :default_mcp_scope, only: [ :new, :create ]

  private

    def default_mcp_scope
      return if params[:scope].present?

      application = Doorkeeper::Application.find_by(uid: params[:client_id])
      scopes = application&.scopes.to_s.split
      params[:scope] = scopes.join(" ") if scopes.any? && (scopes - Mcp::Tools::SCOPES).empty?
    end
end
