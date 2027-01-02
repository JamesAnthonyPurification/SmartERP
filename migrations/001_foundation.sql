-- =====================================================================
-- SmartERP 001: multi-tenant foundation (identity, tenancy, RBAC)
--
-- Isolation model: shared database, shared tables. Every tenant-owned
-- table carries tenant_id, a UNIQUE (tenant_id, id) key that children
-- reference through composite foreign keys, and a FORCEd row-level
-- security policy bound to the transaction-scoped setting app.tenant_id.
-- See docs/TENANT_ARCHITECTURE.md.
-- =====================================================================

-- Tenant context helpers. Settings are always set with set_config(.., true)
-- (transaction-local) so pooled connections never leak context.
CREATE OR REPLACE FUNCTION app_current_tenant() RETURNS uuid
  LANGUAGE sql STABLE
  AS $$ SELECT NULLIF(current_setting('app.tenant_id', true), '')::uuid $$;

CREATE OR REPLACE FUNCTION app_current_user() RETURNS uuid
  LANGUAGE sql STABLE
  AS $$ SELECT NULLIF(current_setting('app.user_id', true), '')::uuid $$;

CREATE OR REPLACE FUNCTION app_is_platform() RETURNS boolean
  LANGUAGE sql STABLE
  AS $$ SELECT COALESCE(current_setting('app.platform', true), '') = 'on' $$;

-- Applies the standard tenant isolation policy to a tenant-owned table.
-- With no tenant context, app_current_tenant() is NULL and no row matches.
CREATE OR REPLACE FUNCTION app_apply_tenant_rls(tbl regclass) RETURNS void
  LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', tbl);
  EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', tbl);
  EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON %s', tbl);
  EXECUTE format(
    'CREATE POLICY tenant_isolation ON %s USING (tenant_id = app_current_tenant()) WITH CHECK (tenant_id = app_current_tenant())',
    tbl);
END $$;

-- ---------------------------------------------------------------------
-- Platform-level tables (not tenant-owned)
-- ---------------------------------------------------------------------
CREATE TABLE tenants (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name          text NOT NULL CHECK (length(btrim(name)) > 0),
  slug          text NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9][a-z0-9-]{1,48}[a-z0-9]$'),
  contact_email text,
  status        text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended')),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

-- Global identities. A user can belong to several tenants via memberships.
-- The runtime role gets column-level grants only, so it can never set
-- is_platform_admin (see migrate.ts).
CREATE TABLE users (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email             text NOT NULL CHECK (position('@' IN email) > 1),
  name              text NOT NULL,
  password_hash     text NOT NULL,
  is_platform_admin boolean NOT NULL DEFAULT false,
  is_active         boolean NOT NULL DEFAULT true,
  created_at        timestamptz NOT NULL DEFAULT now(),
  last_login_at     timestamptz
);
CREATE UNIQUE INDEX users_email_key ON users (lower(email));

-- Opaque server-side sessions. Only the SHA-256 of the token is stored.
-- tenant_id is written by the server after membership validation only.
CREATE TABLE sessions (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_hash   text NOT NULL UNIQUE,
  user_id      uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  tenant_id    uuid REFERENCES tenants (id) ON DELETE CASCADE,
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  expires_at   timestamptz NOT NULL,
  revoked_at   timestamptz,
  ip           text,
  user_agent   text
);
CREATE INDEX sessions_user_idx ON sessions (user_id);

CREATE TABLE auth_events (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event      text NOT NULL,
  email      text,
  user_id    uuid REFERENCES users (id) ON DELETE SET NULL,
  tenant_id  uuid REFERENCES tenants (id) ON DELETE SET NULL,
  ip         text,
  user_agent text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX auth_events_created_idx ON auth_events (created_at DESC);

CREATE TABLE platform_audit_log (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  actor_user_id    uuid REFERENCES users (id) ON DELETE SET NULL,
  action           text NOT NULL,
  target_tenant_id uuid REFERENCES tenants (id) ON DELETE SET NULL,
  details          jsonb NOT NULL DEFAULT '{}',
  ip               text,
  created_at       timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- Tenant-owned foundation tables
-- ---------------------------------------------------------------------
CREATE TABLE roles (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  name        text NOT NULL CHECK (length(btrim(name)) > 0),
  description text,
  permissions text[] NOT NULL DEFAULT '{}',
  is_system   boolean NOT NULL DEFAULT false,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, name)
);

CREATE TABLE memberships (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  user_id       uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  role_id       uuid NOT NULL,
  -- NULL = every warehouse/branch of the tenant; otherwise the allowed scope.
  warehouse_ids uuid[],
  is_active     boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, user_id),
  FOREIGN KEY (tenant_id, role_id) REFERENCES roles (tenant_id, id)
);
CREATE INDEX memberships_user_idx ON memberships (user_id);

CREATE TABLE tenant_settings (
  tenant_id            uuid PRIMARY KEY DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  company_name         text NOT NULL,
  tagline              text NOT NULL DEFAULT 'POS & ERP Management',
  business_type        text,
  address              text,
  phone                text,
  email                text,
  tax_id               text,
  currency_symbol      text NOT NULL DEFAULT '৳',
  currency_code        text NOT NULL DEFAULT 'BDT',
  timezone             text NOT NULL DEFAULT 'Asia/Dhaka',
  default_vat_rate     numeric(5, 2) NOT NULL DEFAULT 0 CHECK (default_vat_rate BETWEEN 0 AND 100),
  invoice_prefix       text NOT NULL DEFAULT 'INV' CHECK (invoice_prefix ~ '^[A-Z0-9]{1,8}$'),
  receipt_footer       text NOT NULL DEFAULT 'Thank you for shopping with us!',
  allow_negative_stock boolean NOT NULL DEFAULT false,
  updated_at           timestamptz NOT NULL DEFAULT now()
);

-- Per-tenant gap-free document numbering (INV-000001, PUR-000001, ...).
CREATE TABLE counters (
  tenant_id uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  key       text NOT NULL,
  value     bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (tenant_id, key)
);

CREATE TABLE activity_logs (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  user_id    uuid REFERENCES users (id) ON DELETE SET NULL,
  action     text NOT NULL,
  entity     text,
  entity_id  uuid,
  summary    text NOT NULL,
  details    jsonb NOT NULL DEFAULT '{}',
  ip         text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX activity_logs_tenant_idx ON activity_logs (tenant_id, created_at DESC);

CREATE TABLE notifications (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  kind       text NOT NULL,
  title      text NOT NULL,
  body       text,
  dedupe_key text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at    timestamptz,
  UNIQUE (tenant_id, dedupe_key)
);

-- ---------------------------------------------------------------------
-- Row-level security
-- ---------------------------------------------------------------------
SELECT app_apply_tenant_rls(t)
FROM unnest(ARRAY['roles', 'tenant_settings', 'counters', 'activity_logs', 'notifications']::regclass[]) AS t;

-- Memberships: tenant-scoped, plus a user may list their own memberships
-- only while no tenant is selected (login / tenant switcher).
ALTER TABLE memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE memberships FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON memberships
  USING (tenant_id = app_current_tenant())
  WITH CHECK (tenant_id = app_current_tenant());
CREATE POLICY own_memberships_read ON memberships FOR SELECT
  USING (app_current_tenant() IS NULL AND user_id = app_current_user());

-- Tenants: a tenant sees itself; a user without a selected tenant sees the
-- tenants they belong to; only the platform context can create or modify.
ALTER TABLE tenants ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenants FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_self_read ON tenants FOR SELECT
  USING (
    id = app_current_tenant()
    OR (app_current_tenant() IS NULL
        AND id IN (SELECT m.tenant_id FROM memberships m WHERE m.user_id = app_current_user()))
  );
CREATE POLICY platform_manage ON tenants
  USING (app_is_platform())
  WITH CHECK (app_is_platform());
