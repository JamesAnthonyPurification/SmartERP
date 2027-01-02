-- =====================================================================
-- SmartERP 002: business modules. Every table is tenant-owned and every
-- reference is a composite (tenant_id, id) foreign key, so a row can never
-- point at another tenant's record even if application code is wrong.
-- =====================================================================

CREATE OR REPLACE FUNCTION app_tenant_tz() RETURNS text
  LANGUAGE sql STABLE
  AS $$ SELECT COALESCE((SELECT timezone FROM tenant_settings WHERE tenant_id = app_current_tenant()), 'UTC') $$;

CREATE OR REPLACE FUNCTION app_tenant_today() RETURNS date
  LANGUAGE sql STABLE
  AS $$ SELECT (now() AT TIME ZONE app_tenant_tz())::date $$;

-- ---------------------------------------------------------------------
-- Catalog & locations
-- ---------------------------------------------------------------------
CREATE TABLE warehouses (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  code       text NOT NULL,
  name       text NOT NULL,
  kind       text NOT NULL DEFAULT 'branch' CHECK (kind IN ('warehouse', 'branch', 'outlet', 'factory')),
  address    text,
  phone      text,
  is_default boolean NOT NULL DEFAULT false,
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, code)
);
CREATE UNIQUE INDEX warehouses_one_default ON warehouses (tenant_id) WHERE is_default;

CREATE TABLE categories (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  name       text NOT NULL CHECK (length(btrim(name)) > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id)
);
CREATE UNIQUE INDEX categories_name_key ON categories (tenant_id, lower(name));

CREATE TABLE products (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id      uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  category_id    uuid,
  sku            text NOT NULL,
  barcode        text,
  name           text NOT NULL CHECK (length(btrim(name)) > 0),
  description    text,
  unit           text NOT NULL DEFAULT 'pcs',
  sale_price     numeric(14, 2) NOT NULL DEFAULT 0 CHECK (sale_price >= 0),
  purchase_price numeric(14, 2) NOT NULL DEFAULT 0 CHECK (purchase_price >= 0),
  avg_cost       numeric(14, 4) NOT NULL DEFAULT 0 CHECK (avg_cost >= 0),
  vat_rate       numeric(5, 2) NOT NULL DEFAULT 0 CHECK (vat_rate BETWEEN 0 AND 100),
  reorder_level  numeric(14, 3) NOT NULL DEFAULT 0 CHECK (reorder_level >= 0),
  is_active      boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, sku),
  FOREIGN KEY (tenant_id, category_id) REFERENCES categories (tenant_id, id)
);
CREATE UNIQUE INDEX products_barcode_key ON products (tenant_id, barcode) WHERE barcode IS NOT NULL;
CREATE INDEX products_name_idx ON products (tenant_id, lower(name));

CREATE TABLE stock_levels (
  tenant_id    uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  warehouse_id uuid NOT NULL,
  product_id   uuid NOT NULL,
  qty          numeric(14, 3) NOT NULL DEFAULT 0,
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, warehouse_id, product_id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);
CREATE INDEX stock_levels_product_idx ON stock_levels (tenant_id, product_id);

-- Append-only inventory ledger (UPDATE/DELETE revoked from the app role).
CREATE TABLE stock_movements (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  product_id    uuid NOT NULL,
  warehouse_id  uuid NOT NULL,
  qty_change    numeric(14, 3) NOT NULL CHECK (qty_change <> 0),
  unit_cost     numeric(14, 4) NOT NULL DEFAULT 0,
  balance_after numeric(14, 3) NOT NULL,
  kind          text NOT NULL CHECK (kind IN (
                  'purchase', 'sale', 'sale_void', 'sale_return', 'adjustment', 'opening',
                  'transfer_in', 'transfer_out', 'production_in', 'production_out',
                  'replacement_in', 'replacement_out')),
  ref_type      text,
  ref_id        uuid,
  ref_number    text,
  note          text,
  user_id       uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id)
);
CREATE INDEX stock_movements_product_idx ON stock_movements (tenant_id, product_id, created_at DESC);

-- ---------------------------------------------------------------------
-- Parties
-- ---------------------------------------------------------------------
CREATE TABLE customers (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  code         text NOT NULL,
  name         text NOT NULL CHECK (length(btrim(name)) > 0),
  phone        text,
  email        text,
  address      text,
  credit_limit numeric(14, 2) CHECK (credit_limit >= 0), -- NULL = no limit
  is_active    boolean NOT NULL DEFAULT true,
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, code)
);
CREATE INDEX customers_phone_idx ON customers (tenant_id, phone);

CREATE TABLE suppliers (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  code       text NOT NULL,
  name       text NOT NULL CHECK (length(btrim(name)) > 0),
  phone      text,
  email      text,
  address    text,
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, code)
);

-- ---------------------------------------------------------------------
-- Double-entry accounting
-- ---------------------------------------------------------------------
CREATE TABLE accounts (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id      uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  code           text NOT NULL,
  name           text NOT NULL,
  type           text NOT NULL CHECK (type IN ('asset', 'liability', 'equity', 'income', 'expense')),
  system_key     text,
  is_money       boolean NOT NULL DEFAULT false,
  money_kind     text CHECK (money_kind IN ('cash', 'bank', 'mobile')),
  bank_name      text,
  account_number text,
  is_active      boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, code),
  CHECK (NOT is_money OR (type = 'asset' AND money_kind IS NOT NULL))
);
CREATE UNIQUE INDEX accounts_system_key ON accounts (tenant_id, system_key) WHERE system_key IS NOT NULL;

-- Immutable once posted (UPDATE/DELETE revoked); corrections are reversals.
CREATE TABLE journal_entries (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number      text NOT NULL,
  entry_date  date NOT NULL,
  memo        text NOT NULL,
  ref_type    text,
  ref_id      uuid,
  reverses_id uuid,
  user_id     uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, reverses_id) REFERENCES journal_entries (tenant_id, id)
);
CREATE INDEX journal_entries_date_idx ON journal_entries (tenant_id, entry_date);

CREATE TABLE journal_lines (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  entry_id   uuid NOT NULL,
  account_id uuid NOT NULL,
  debit      numeric(14, 2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit     numeric(14, 2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  memo       text,
  CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0)),
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, entry_id) REFERENCES journal_entries (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id)
);
CREATE INDEX journal_lines_entry_idx ON journal_lines (tenant_id, entry_id);
CREATE INDEX journal_lines_account_idx ON journal_lines (tenant_id, account_id);

-- Every journal entry must balance when the transaction commits.
CREATE OR REPLACE FUNCTION app_check_journal_balanced() RETURNS trigger
  LANGUAGE plpgsql AS $$
DECLARE
  eid uuid := COALESCE(NEW.entry_id, OLD.entry_id);
  d numeric;
  c numeric;
BEGIN
  SELECT COALESCE(sum(debit), 0), COALESCE(sum(credit), 0) INTO d, c
  FROM journal_lines WHERE entry_id = eid;
  IF d <> c THEN
    RAISE EXCEPTION 'Journal entry is not balanced (debit %, credit %)', d, c;
  END IF;
  RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER journal_lines_balanced
  AFTER INSERT OR UPDATE OR DELETE ON journal_lines
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION app_check_journal_balanced();

-- ---------------------------------------------------------------------
-- Sales
-- ---------------------------------------------------------------------
CREATE TABLE sales (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  customer_id      uuid,
  warehouse_id     uuid NOT NULL,
  sale_date        timestamptz NOT NULL DEFAULT now(),
  subtotal         numeric(14, 2) NOT NULL CHECK (subtotal >= 0),
  discount         numeric(14, 2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
  vat_amount       numeric(14, 2) NOT NULL DEFAULT 0 CHECK (vat_amount >= 0),
  total            numeric(14, 2) NOT NULL CHECK (total >= 0),
  paid_amount      numeric(14, 2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  due_amount       numeric(14, 2) NOT NULL DEFAULT 0 CHECK (due_amount >= 0),
  returned_amount  numeric(14, 2) NOT NULL DEFAULT 0 CHECK (returned_amount >= 0),
  cost_total       numeric(14, 2) NOT NULL DEFAULT 0,
  status           text NOT NULL DEFAULT 'completed' CHECK (status IN ('completed', 'void')),
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  voided_at        timestamptz,
  voided_by        uuid REFERENCES users (id) ON DELETE SET NULL,
  void_reason      text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, customer_id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, customer_id) REFERENCES customers (tenant_id, id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);
CREATE INDEX sales_date_idx ON sales (tenant_id, sale_date DESC);
CREATE INDEX sales_customer_due_idx ON sales (tenant_id, customer_id) WHERE due_amount > 0;

CREATE TABLE sale_items (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  sale_id         uuid NOT NULL,
  product_id      uuid NOT NULL,
  qty             numeric(14, 3) NOT NULL CHECK (qty > 0),
  unit_price      numeric(14, 2) NOT NULL CHECK (unit_price >= 0),
  discount        numeric(14, 2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
  vat_rate        numeric(5, 2) NOT NULL DEFAULT 0,
  vat_amount      numeric(14, 2) NOT NULL DEFAULT 0,
  line_total      numeric(14, 2) NOT NULL CHECK (line_total >= 0),
  unit_cost       numeric(14, 4) NOT NULL DEFAULT 0,
  returned_qty    numeric(14, 3) NOT NULL DEFAULT 0 CHECK (returned_qty >= 0 AND returned_qty <= qty),
  returned_amount numeric(14, 2) NOT NULL DEFAULT 0 CHECK (returned_amount >= 0),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, sale_id),
  FOREIGN KEY (tenant_id, sale_id) REFERENCES sales (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);
CREATE INDEX sale_items_sale_idx ON sale_items (tenant_id, sale_id);
CREATE INDEX sale_items_product_idx ON sale_items (tenant_id, product_id);

CREATE TABLE sale_payments (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  sale_id    uuid NOT NULL,
  account_id uuid NOT NULL,
  amount     numeric(14, 2) NOT NULL CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, sale_id) REFERENCES sales (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id)
);
CREATE INDEX sale_payments_sale_idx ON sale_payments (tenant_id, sale_id);

-- Due collection. The allocation carries customer_id so the database
-- guarantees a payment is only applied to that same customer's invoices.
CREATE TABLE customer_payments (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  customer_id      uuid NOT NULL,
  account_id       uuid NOT NULL,
  amount           numeric(14, 2) NOT NULL CHECK (amount > 0),
  payment_date     date NOT NULL,
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, customer_id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, customer_id) REFERENCES customers (tenant_id, id),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

CREATE TABLE customer_payment_allocations (
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  payment_id  uuid NOT NULL,
  sale_id     uuid NOT NULL,
  customer_id uuid NOT NULL,
  amount      numeric(14, 2) NOT NULL CHECK (amount > 0),
  PRIMARY KEY (tenant_id, payment_id, sale_id),
  FOREIGN KEY (tenant_id, payment_id, customer_id) REFERENCES customer_payments (tenant_id, id, customer_id),
  FOREIGN KEY (tenant_id, sale_id, customer_id) REFERENCES sales (tenant_id, id, customer_id)
);
CREATE INDEX customer_payment_alloc_sale_idx ON customer_payment_allocations (tenant_id, sale_id);

CREATE TABLE sale_returns (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  sale_id          uuid NOT NULL,
  warehouse_id     uuid NOT NULL,
  return_date      timestamptz NOT NULL DEFAULT now(),
  amount           numeric(14, 2) NOT NULL CHECK (amount >= 0),
  amount_ex_vat    numeric(14, 2) NOT NULL,
  vat_amount       numeric(14, 2) NOT NULL DEFAULT 0,
  cost_amount      numeric(14, 2) NOT NULL DEFAULT 0,
  due_reduction    numeric(14, 2) NOT NULL DEFAULT 0 CHECK (due_reduction >= 0),
  refund_amount    numeric(14, 2) NOT NULL DEFAULT 0 CHECK (refund_amount >= 0),
  account_id       uuid,
  restock          boolean NOT NULL DEFAULT true,
  reason           text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, sale_id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, sale_id) REFERENCES sales (tenant_id, id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);
CREATE INDEX sale_returns_date_idx ON sale_returns (tenant_id, return_date DESC);

CREATE TABLE sale_return_items (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  return_id    uuid NOT NULL,
  sale_id      uuid NOT NULL,
  sale_item_id uuid NOT NULL,
  product_id   uuid NOT NULL,
  qty          numeric(14, 3) NOT NULL CHECK (qty > 0),
  amount       numeric(14, 2) NOT NULL,
  unit_cost    numeric(14, 4) NOT NULL DEFAULT 0,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, return_id, sale_id) REFERENCES sale_returns (tenant_id, id, sale_id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, sale_item_id, sale_id) REFERENCES sale_items (tenant_id, id, sale_id),
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);

CREATE TABLE replacements (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id           uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number              text NOT NULL,
  sale_id             uuid,
  customer_id         uuid,
  warehouse_id        uuid NOT NULL,
  returned_product_id uuid NOT NULL,
  returned_qty        numeric(14, 3) NOT NULL CHECK (returned_qty > 0),
  restock_returned    boolean NOT NULL DEFAULT false,
  issued_product_id   uuid NOT NULL,
  issued_qty          numeric(14, 3) NOT NULL CHECK (issued_qty > 0),
  issued_cost         numeric(14, 2) NOT NULL DEFAULT 0,
  charge_amount       numeric(14, 2) NOT NULL DEFAULT 0 CHECK (charge_amount >= 0),
  account_id          uuid,
  reason              text,
  journal_entry_id    uuid,
  user_id             uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, sale_id) REFERENCES sales (tenant_id, id),
  FOREIGN KEY (tenant_id, customer_id) REFERENCES customers (tenant_id, id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, returned_product_id) REFERENCES products (tenant_id, id),
  FOREIGN KEY (tenant_id, issued_product_id) REFERENCES products (tenant_id, id),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

-- ---------------------------------------------------------------------
-- Purchasing (Stock In) & supplier payables
-- ---------------------------------------------------------------------
CREATE TABLE purchases (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  supplier_id      uuid,
  warehouse_id     uuid NOT NULL,
  purchase_date    date NOT NULL,
  reference        text,
  total            numeric(14, 2) NOT NULL CHECK (total >= 0),
  paid_amount      numeric(14, 2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  due_amount       numeric(14, 2) NOT NULL DEFAULT 0 CHECK (due_amount >= 0),
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, supplier_id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, supplier_id) REFERENCES suppliers (tenant_id, id),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);
CREATE INDEX purchases_date_idx ON purchases (tenant_id, purchase_date DESC);

CREATE TABLE purchase_items (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  purchase_id uuid NOT NULL,
  product_id  uuid NOT NULL,
  qty         numeric(14, 3) NOT NULL CHECK (qty > 0),
  unit_cost   numeric(14, 2) NOT NULL CHECK (unit_cost >= 0),
  line_total  numeric(14, 2) NOT NULL,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, purchase_id) REFERENCES purchases (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);

CREATE TABLE supplier_payments (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  supplier_id      uuid NOT NULL,
  account_id       uuid NOT NULL,
  amount           numeric(14, 2) NOT NULL CHECK (amount > 0),
  payment_date     date NOT NULL,
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, id, supplier_id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, supplier_id) REFERENCES suppliers (tenant_id, id),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

CREATE TABLE supplier_payment_allocations (
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  payment_id  uuid NOT NULL,
  purchase_id uuid NOT NULL,
  supplier_id uuid NOT NULL,
  amount      numeric(14, 2) NOT NULL CHECK (amount > 0),
  PRIMARY KEY (tenant_id, payment_id, purchase_id),
  FOREIGN KEY (tenant_id, payment_id, supplier_id) REFERENCES supplier_payments (tenant_id, id, supplier_id),
  FOREIGN KEY (tenant_id, purchase_id, supplier_id) REFERENCES purchases (tenant_id, id, supplier_id)
);

-- ---------------------------------------------------------------------
-- Stock operations
-- ---------------------------------------------------------------------
CREATE TABLE stock_adjustments (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  warehouse_id     uuid NOT NULL,
  reason           text NOT NULL CHECK (reason IN ('count', 'damage', 'expired', 'lost', 'opening', 'other')),
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

CREATE TABLE stock_adjustment_items (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  adjustment_id uuid NOT NULL,
  product_id    uuid NOT NULL,
  qty_change    numeric(14, 3) NOT NULL CHECK (qty_change <> 0),
  unit_cost     numeric(14, 4) NOT NULL DEFAULT 0,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, adjustment_id) REFERENCES stock_adjustments (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);

CREATE TABLE stock_transfers (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id         uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number            text NOT NULL,
  from_warehouse_id uuid NOT NULL,
  to_warehouse_id   uuid NOT NULL,
  note              text,
  user_id           uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (from_warehouse_id <> to_warehouse_id),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, from_warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, to_warehouse_id) REFERENCES warehouses (tenant_id, id)
);

CREATE TABLE stock_transfer_items (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  transfer_id uuid NOT NULL,
  product_id  uuid NOT NULL,
  qty         numeric(14, 3) NOT NULL CHECK (qty > 0),
  unit_cost   numeric(14, 4) NOT NULL DEFAULT 0,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, transfer_id) REFERENCES stock_transfers (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);

CREATE TABLE production_orders (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id         uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number            text NOT NULL,
  warehouse_id      uuid NOT NULL,
  output_product_id uuid NOT NULL,
  output_qty        numeric(14, 3) NOT NULL CHECK (output_qty > 0),
  materials_cost    numeric(14, 2) NOT NULL DEFAULT 0,
  extra_cost        numeric(14, 2) NOT NULL DEFAULT 0 CHECK (extra_cost >= 0),
  unit_cost         numeric(14, 4) NOT NULL DEFAULT 0,
  account_id        uuid,
  note              text,
  journal_entry_id  uuid,
  user_id           uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at        timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id),
  FOREIGN KEY (tenant_id, output_product_id) REFERENCES products (tenant_id, id),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

CREATE TABLE production_inputs (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id           uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  production_order_id uuid NOT NULL,
  product_id          uuid NOT NULL,
  qty                 numeric(14, 3) NOT NULL CHECK (qty > 0),
  unit_cost           numeric(14, 4) NOT NULL DEFAULT 0,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, production_order_id) REFERENCES production_orders (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, product_id) REFERENCES products (tenant_id, id)
);

-- ---------------------------------------------------------------------
-- Finance
-- ---------------------------------------------------------------------
CREATE TABLE finance_entries (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id           uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number              text NOT NULL,
  kind                text NOT NULL CHECK (kind IN ('expense', 'income')),
  entry_date          date NOT NULL,
  category_account_id uuid NOT NULL,
  money_account_id    uuid NOT NULL,
  amount              numeric(14, 2) NOT NULL CHECK (amount > 0),
  party               text,
  reference           text,
  note                text,
  journal_entry_id    uuid,
  user_id             uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, category_account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, money_account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);
CREATE INDEX finance_entries_date_idx ON finance_entries (tenant_id, entry_date DESC);

-- Bank deposits and any movement of money between cash/bank/mobile accounts.
CREATE TABLE fund_transfers (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  number           text NOT NULL,
  from_account_id  uuid NOT NULL,
  to_account_id    uuid NOT NULL,
  amount           numeric(14, 2) NOT NULL CHECK (amount > 0),
  transfer_date    date NOT NULL,
  reference        text,
  note             text,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CHECK (from_account_id <> to_account_id),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, from_account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, to_account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

-- ---------------------------------------------------------------------
-- HR & payroll
-- ---------------------------------------------------------------------
CREATE TABLE employees (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  code         text NOT NULL,
  name         text NOT NULL CHECK (length(btrim(name)) > 0),
  phone        text,
  email        text,
  designation  text,
  department   text,
  join_date    date,
  base_salary  numeric(14, 2) NOT NULL DEFAULT 0 CHECK (base_salary >= 0),
  warehouse_id uuid,
  address      text,
  is_active    boolean NOT NULL DEFAULT true,
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, code),
  FOREIGN KEY (tenant_id, warehouse_id) REFERENCES warehouses (tenant_id, id)
);

CREATE TABLE attendance (
  tenant_id   uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  employee_id uuid NOT NULL,
  work_date   date NOT NULL,
  status      text NOT NULL CHECK (status IN ('present', 'absent', 'late', 'half_day', 'leave', 'holiday')),
  check_in    time,
  check_out   time,
  note        text,
  updated_by  uuid REFERENCES users (id) ON DELETE SET NULL,
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, employee_id, work_date),
  FOREIGN KEY (tenant_id, employee_id) REFERENCES employees (tenant_id, id)
);
CREATE INDEX attendance_date_idx ON attendance (tenant_id, work_date);

CREATE TABLE payroll_runs (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  period           text NOT NULL CHECK (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  status           text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'paid')),
  total            numeric(14, 2) NOT NULL DEFAULT 0,
  account_id       uuid,
  paid_date        date,
  journal_entry_id uuid,
  user_id          uuid REFERENCES users (id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, period),
  FOREIGN KEY (tenant_id, account_id) REFERENCES accounts (tenant_id, id),
  FOREIGN KEY (tenant_id, journal_entry_id) REFERENCES journal_entries (tenant_id, id)
);

CREATE TABLE payroll_items (
  tenant_id     uuid NOT NULL DEFAULT app_current_tenant() REFERENCES tenants (id) ON DELETE CASCADE,
  run_id        uuid NOT NULL,
  employee_id   uuid NOT NULL,
  base_salary   numeric(14, 2) NOT NULL,
  days_in_month integer NOT NULL,
  absent_days   numeric(6, 1) NOT NULL DEFAULT 0,
  deduction     numeric(14, 2) NOT NULL DEFAULT 0 CHECK (deduction >= 0),
  bonus         numeric(14, 2) NOT NULL DEFAULT 0 CHECK (bonus >= 0),
  net_pay       numeric(14, 2) NOT NULL CHECK (net_pay >= 0),
  PRIMARY KEY (tenant_id, run_id, employee_id),
  FOREIGN KEY (tenant_id, run_id) REFERENCES payroll_runs (tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, employee_id) REFERENCES employees (tenant_id, id)
);

-- ---------------------------------------------------------------------
-- Row-level security for every table above
-- ---------------------------------------------------------------------
SELECT app_apply_tenant_rls(t)
FROM unnest(ARRAY[
  'warehouses', 'categories', 'products', 'stock_levels', 'stock_movements',
  'customers', 'suppliers', 'accounts', 'journal_entries', 'journal_lines',
  'sales', 'sale_items', 'sale_payments', 'customer_payments', 'customer_payment_allocations',
  'sale_returns', 'sale_return_items', 'replacements',
  'purchases', 'purchase_items', 'supplier_payments', 'supplier_payment_allocations',
  'stock_adjustments', 'stock_adjustment_items', 'stock_transfers', 'stock_transfer_items',
  'production_orders', 'production_inputs',
  'finance_entries', 'fund_transfers',
  'employees', 'attendance', 'payroll_runs', 'payroll_items'
]::regclass[]) AS t;
