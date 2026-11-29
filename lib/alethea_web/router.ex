defmodule AletheaWeb.Router do
  use AletheaWeb, :router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {AletheaWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(AletheaWeb.Plugs.ProfessionalAuth, :fetch_current_professional)
  end

  # Auth routes need a different root layout (no sidebar/topbar)
  pipeline :browser_auth do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {AletheaWeb.Layouts, :auth})
    plug(:put_layout, false)
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(AletheaWeb.Plugs.ProfessionalAuth, :fetch_current_professional)
  end

  # Landing page (`GET /`) — same HTML doc shell as :browser, but
  # no `#auth-layout` wrapper. The editorial home needs full-bleed
  # hero, two-column CTA, and the three-step band to use the full
  # viewport; the auth-layout's centred flex box would box them in.
  pipeline :landing do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {AletheaWeb.Layouts, :landing})
    plug(:put_layout, false)
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(AletheaWeb.Plugs.ProfessionalAuth, :fetch_current_professional)
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  pipeline :require_auth do
    plug(AletheaWeb.Plugs.ProfessionalAuth, :require_authenticated_professional)
  end

  pipeline :require_admin do
    plug(AletheaWeb.Plugs.ProfessionalAuth, :require_admin)
  end

  pipeline :require_entitlement do
    plug(AletheaWeb.Plugs.ProfessionalAuth, :require_entitled_professional)
  end

  pipeline :redirect_if_auth do
    plug(AletheaWeb.Plugs.ProfessionalAuth, :redirect_if_authenticated)
  end

  # Health check endpoints (no auth required)
  scope "/health", AletheaWeb do
    get("/", HealthController, :liveness)
    get("/ready", HealthController, :readiness)
  end

  # Telegram webhook route.
  #
  # The POST `/webhooks/telegram/` route is behind the
  # `TelegramSecretToken` plug (validates the
  # `X-Telegram-Bot-Api-Secret-Token` header against
  # `BotConfig.secret_token/0`). Patient onboarding happens only through
  # the bot's `/start <token>` on this route. The former public GET
  # `/webhooks/telegram/auth` web fallback was removed: it bound a
  # caller-supplied chat_id with no proof the caller owned that chat.
  pipeline :telegram_webhook do
    plug(:accepts, ["json"])
    plug(AletheaWeb.Plugs.TelegramSecretToken)
  end

  scope "/webhooks/telegram", AletheaWeb do
    pipe_through(:telegram_webhook)

    post("/", TelegramWebhookController, :update)
  end

  # Paddle Billing webhook. `PaddleSignature` verifies the
  # `Paddle-Signature` HMAC against the raw body before the controller runs.
  pipeline :paddle_webhook do
    plug(:accepts, ["json"])
    plug(AletheaWeb.Plugs.PaddleSignature)
  end

  scope "/webhooks/paddle", AletheaWeb do
    pipe_through(:paddle_webhook)

    post("/", PaddleWebhookController, :create)
  end

  scope "/", AletheaWeb do
    pipe_through([:landing])

    get("/", PageController, :home)
    post("/waitlist", WaitlistController, :create)
  end

  scope "/", AletheaWeb do
    pipe_through([:browser_auth, :redirect_if_auth])

    # Controller-based auth (working properly)
    get("/login", SessionController, :new)
    post("/login", SessionController, :create)
    get("/register", RegistrationController, :new)
    post("/register", RegistrationController, :create)
  end

  scope "/", AletheaWeb do
    pipe_through(:browser)

    delete("/logout", SessionController, :delete)
  end

  # Operator pages. Only professionals listed in ADMIN_EMAILS get in;
  # everyone else sees the regular 404.
  scope "/admin", AletheaWeb do
    pipe_through([:browser, :require_auth, :require_admin])

    get("/waitlist.csv", AdminWaitlistController, :export)

    live_session :admin,
      on_mount: [
        {AletheaWeb.Plugs.ProfessionalAuth, :mount_current_professional},
        {AletheaWeb.Plugs.ProfessionalAuth, :require_authenticated_professional},
        {AletheaWeb.Plugs.ProfessionalAuth, :require_admin}
      ] do
      live("/waitlist", Admin.WaitlistLive, :index)
      live("/oban-dashboard", ObanDashboardLive, :index)
    end
  end

  # Billing stays reachable for professionals without paid access, so a
  # lapsed professional can always see their status, pay, or log out.
  scope "/", AletheaWeb do
    pipe_through([:browser, :require_auth])

    live_session :billing,
      on_mount: [
        {AletheaWeb.Plugs.ProfessionalAuth, :mount_current_professional},
        {AletheaWeb.Plugs.ProfessionalAuth, :require_authenticated_professional}
      ] do
      live("/billing", BillingLive, :index)
    end
  end

  scope "/", AletheaWeb do
    pipe_through([:browser, :require_auth, :require_entitlement])

    live_session :require_authenticated_professional,
      on_mount: [
        {AletheaWeb.Plugs.ProfessionalAuth, :mount_current_professional},
        {AletheaWeb.Plugs.ProfessionalAuth, :require_authenticated_professional},
        {AletheaWeb.Plugs.ProfessionalAuth, :require_entitled_professional}
      ] do
      live("/dashboard", DashboardLive, :index)
      live("/dashboard/patients/:id", DashboardLive, :show)
      live("/dashboard/patients/:id/:tab", DashboardLive, :show)
      live("/patients", PatientLive.Index, :index)
      live("/settings", AccountSettingsLive, :index)
      live("/patients/new", PatientLive.Index, :new)

      live(
        "/patients/:patient_id/target_behaviors/new",
        TargetBehaviorLive.New,
        :new
      )

      live(
        "/patients/:patient_id/target_behaviors/:id/review",
        TargetBehaviorLive.Review,
        :show
      )

      live("/patients/:patient_id/consultation", ConsultationLive, :index)
      live("/patients/:patient_id/clinical-notes", ClinicalNoteLive.Index, :index)
      live("/patients/:patient_id/sessions", SessionRecordingLive.Index, :index)
      live("/patients/:patient_id/sessions/:id", SessionRecordingLive.Show, :show)
      live("/patients/:patient_id/triggers", TriggersLive.Index, :index)
      live("/patients/:patient_id/triggers/messages/:message_id", TriggersLive.MessageView, :show)

      live("/prototype/clinical-review", ClinicalReviewPrototypeLive, :index)
      live("/prototype/eorc-shape", EorcShapeComparisonPrototypeLive, :index)
    end
  end
end
