-- 01_schema.sql
-- PostgreSQL 16+ (Cloud SQL compatible). Creates the 'trading' schema and all objects.

-- Extensions
CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_uuid()
CREATE EXTENSION IF NOT EXISTS citext;

-- Schema
CREATE SCHEMA IF NOT EXISTS trading;
SET search_path = trading, public;

-- Updated-at trigger
CREATE OR REPLACE FUNCTION trading.set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Enums (idempotent)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='user_role') THEN
    CREATE TYPE user_role AS ENUM ('OWNER','DEVELOPER','ADMIN');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='instrument_type') THEN
    CREATE TYPE instrument_type AS ENUM ('EQUITY','ETF','INDEX');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='bar_interval') THEN
    CREATE TYPE bar_interval AS ENUM ('1m','5m','15m','30m','1h','1d','1w','1mo');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='corp_action_type') THEN
    CREATE TYPE corp_action_type AS ENUM ('DIVIDEND','SPLIT','SPINOFF','MERGER','OTHER');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='trade_side') THEN
    CREATE TYPE trade_side AS ENUM ('BUY','SELL');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='alert_channel') THEN
    CREATE TYPE alert_channel AS ENUM ('EMAIL','TELEGRAM','SLACK');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname='alert_status') THEN
    CREATE TYPE alert_status AS ENUM ('QUEUED','SENT','FAILED','ACKED');
  END IF;
END$$;

-- Exchanges / Holidays / Tick sizes
CREATE TABLE IF NOT EXISTS exchanges (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  code        TEXT UNIQUE NOT NULL,         -- e.g., 'SGX'
  name        TEXT NOT NULL,
  timezone    TEXT NOT NULL,                -- e.g., 'Asia/Singapore'
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE TRIGGER set_updated_at_exchanges
  BEFORE UPDATE ON exchanges FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS holidays (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  exchange_id UUID NOT NULL REFERENCES exchanges(id) ON DELETE CASCADE,
  holiday_date DATE NOT NULL,
  description TEXT,
  UNIQUE (exchange_id, holiday_date)
);

CREATE TABLE IF NOT EXISTS tick_size_tables (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name        TEXT NOT NULL UNIQUE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE TRIGGER set_updated_at_tick_size_tables
  BEFORE UPDATE ON tick_size_tables FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS tick_size_rules (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  table_id    UUID NOT NULL REFERENCES tick_size_tables(id) ON DELETE CASCADE,
  min_price   NUMERIC(18,6) NOT NULL CHECK (min_price >= 0),
  max_price   NUMERIC(18,6),                  -- NULL => no upper bound
  tick_size   NUMERIC(18,6) NOT NULL CHECK (tick_size > 0),
  CHECK (max_price IS NULL OR max_price > min_price)
);
CREATE INDEX IF NOT EXISTS tick_rules_tbl_idx ON tick_size_rules(table_id, min_price, max_price);

-- Users & notifications
CREATE TABLE IF NOT EXISTS users (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  email        CITEXT UNIQUE NOT NULL,
  display_name TEXT,
  role         user_role NOT NULL DEFAULT 'OWNER',
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE TRIGGER set_updated_at_users
  BEFORE UPDATE ON users FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS notification_channels (
  id        UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id   UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  channel   alert_channel NOT NULL,
  address   TEXT NOT NULL,                    -- email / chat id / webhook
  is_default BOOLEAN NOT NULL DEFAULT FALSE,
  UNIQUE (user_id, channel, address)
);

-- Securities (incl. indices like ^STI)
CREATE TABLE IF NOT EXISTS securities (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  ticker             TEXT NOT NULL,           -- Yahoo symbol, e.g. 'D05.SI', '^STI'
  name               TEXT,
  exchange_id        UUID REFERENCES exchanges(id),
  currency           CHAR(3) NOT NULL,
  instrument_type    instrument_type NOT NULL,
  board_lot          INTEGER NOT NULL DEFAULT 100 CHECK (board_lot > 0),
  tick_size_table_id UUID REFERENCES tick_size_tables(id),
  sector             TEXT,
  industry           TEXT,
  isin               TEXT,
  UNIQUE (ticker)
);

CREATE TABLE IF NOT EXISTS security_overrides (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  security_id      UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  sector_override  TEXT,
  industry_override TEXT,
  notes            TEXT,
  UNIQUE (security_id)
);

-- Market data
CREATE TABLE IF NOT EXISTS price_bars (
  security_id  UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  ts           TIMESTAMPTZ NOT NULL,            -- bar end (UTC)
  interval     bar_interval NOT NULL,
  open         NUMERIC(18,6) NOT NULL CHECK (open  >= 0),
  high         NUMERIC(18,6) NOT NULL CHECK (high  >= 0),
  low          NUMERIC(18,6) NOT NULL CHECK (low   >= 0),
  close        NUMERIC(18,6) NOT NULL CHECK (close >= 0),
  volume       BIGINT NOT NULL CHECK (volume >= 0),
  adj_close    NUMERIC(18,6),
  source       TEXT NOT NULL DEFAULT 'yahoo',
  PRIMARY KEY (security_id, ts, interval),
  CHECK (high >= GREATEST(open, close)
     AND low  <= LEAST(open, close)
     AND high >= low)
);
CREATE INDEX IF NOT EXISTS price_bars_recent_idx
  ON price_bars (security_id, interval, ts DESC);

CREATE TABLE IF NOT EXISTS corporate_actions (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  security_id UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  ex_date     DATE NOT NULL,
  ca_type     corp_action_type NOT NULL,
  amount      NUMERIC(18,6),
  currency    CHAR(3),
  split_ratio NUMERIC(18,8),
  notes       TEXT,
  UNIQUE (security_id, ex_date, ca_type)
);

-- Indicator cache (includes RSI on ^STI)
CREATE TABLE IF NOT EXISTS indicator_cache (
  security_id         UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  ts                  TIMESTAMPTZ NOT NULL,
  interval            bar_interval NOT NULL,
  indicator_name      TEXT NOT NULL,             -- 'EMA', 'RSI', 'MACD', 'BOLL', 'ATR', '52W'
  params_fingerprint  CHAR(32) NOT NULL,         -- md5 of params
  values_json         JSONB NOT NULL,            -- {"value":...} or {"upper":...}
  PRIMARY KEY (security_id, ts, interval, indicator_name, params_fingerprint)
);
CREATE INDEX IF NOT EXISTS indicator_lookup_idx
  ON indicator_cache (security_id, indicator_name, interval, ts DESC);

-- Fee model & portfolios
CREATE TABLE IF NOT EXISTS fee_model (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name             TEXT NOT NULL UNIQUE,
  currency         CHAR(3) NOT NULL DEFAULT 'SGD',
  commission_bps   NUMERIC(10,4) NOT NULL DEFAULT 0 CHECK (commission_bps >= 0),
  min_fee          NUMERIC(18,6) NOT NULL DEFAULT 0 CHECK (min_fee >= 0),
  trading_fee_bps  NUMERIC(10,4) NOT NULL DEFAULT 0 CHECK (trading_fee_bps >= 0),
  clearing_fee_bps NUMERIC(10,4) NOT NULL DEFAULT 0 CHECK (clearing_fee_bps >= 0),
  gst_rate         NUMERIC(5,2) NOT NULL DEFAULT 0 CHECK (gst_rate >= 0 AND gst_rate <= 100),
  notes            TEXT,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE TRIGGER set_updated_at_fee_model
  BEFORE UPDATE ON fee_model FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS portfolios (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id             UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name                TEXT NOT NULL,
  base_ccy            CHAR(3) NOT NULL DEFAULT 'SGD',
  settlement_lock_days SMALLINT NOT NULL DEFAULT 2 CHECK (settlement_lock_days BETWEEN 0 AND 10),
  fee_model_id        UUID REFERENCES fee_model(id),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (user_id, name)
);
CREATE TRIGGER set_updated_at_portfolios
  BEFORE UPDATE ON portfolios FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS holdings (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  portfolio_id    UUID NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
  security_id     UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  quantity        NUMERIC(20,4) NOT NULL CHECK (quantity >= 0),
  avg_price       NUMERIC(18,6),
  cost_basis_ccy  CHAR(3),
  fx_rate         NUMERIC(18,8),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (portfolio_id, security_id)
);
CREATE TRIGGER set_updated_at_holdings
  BEFORE UPDATE ON holdings FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

-- Strategies & portfolio strategy sets
CREATE TABLE IF NOT EXISTS strategies (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id     UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name         TEXT NOT NULL,
  is_template  BOOLEAN NOT NULL DEFAULT FALSE,
  version      INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
  spec_json    JSONB NOT NULL,                   -- YAML parsed to JSON (incl. VSM/STI filters)
  tags         TEXT[] DEFAULT '{}',
  notes        TEXT,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (owner_id, name, version)
);
CREATE TRIGGER set_updated_at_strategies
  BEFORE UPDATE ON strategies FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS portfolio_strategy_set (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  portfolio_id UUID NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
  name         TEXT NOT NULL,
  version      INTEGER NOT NULL DEFAULT 1 CHECK (version >= 1),
  notes        TEXT,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (portfolio_id, name, version)
);
CREATE TRIGGER set_updated_at_pss
  BEFORE UPDATE ON portfolio_strategy_set FOR EACH ROW EXECUTE FUNCTION trading.set_updated_at();

CREATE TABLE IF NOT EXISTS portfolio_strategy_item (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  set_id       UUID NOT NULL REFERENCES portfolio_strategy_set(id) ON DELETE CASCADE,
  security_id  UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  strategy_id  UUID NOT NULL REFERENCES strategies(id) ON DELETE RESTRICT,
  active_flag  BOOLEAN NOT NULL DEFAULT TRUE,
  UNIQUE (set_id, security_id)
);

-- Backtests & trades
CREATE TABLE IF NOT EXISTS backtest_runs (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id        UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  portfolio_id    UUID NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
  strategy_set_id UUID NOT NULL REFERENCES portfolio_strategy_set(id) ON DELETE RESTRICT,
  name            TEXT NOT NULL,
  start_date      DATE NOT NULL,
  end_date        DATE NOT NULL,
  base_ccy        CHAR(3) NOT NULL,
  initial_cash    NUMERIC(20,2) NOT NULL CHECK (initial_cash >= 0),
  fee_model_id    UUID REFERENCES fee_model(id),
  slippage_bps    NUMERIC(10,4) NOT NULL DEFAULT 0 CHECK (slippage_bps >= 0),
  inputs_json     JSONB NOT NULL,
  metrics_json    JSONB,
  kpis_json       JSONB,
  equity_curve_ref TEXT,
  trade_log_ref   TEXT,
  tags            TEXT[] DEFAULT '{}',
  notes           TEXT,
  oos_flag        BOOLEAN NOT NULL DEFAULT FALSE,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS backtest_by_portfolio ON backtest_runs (portfolio_id, created_at DESC);

CREATE TABLE IF NOT EXISTS trades (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  run_id      UUID NOT NULL REFERENCES backtest_runs(id) ON DELETE CASCADE,
  security_id UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  ts          TIMESTAMPTZ NOT NULL,
  side        trade_side NOT NULL,
  quantity    NUMERIC(20,4) NOT NULL CHECK (quantity > 0),
  fill_price  NUMERIC(18,6) NOT NULL CHECK (fill_price >= 0),
  fees_total  NUMERIC(18,6) NOT NULL DEFAULT 0 CHECK (fees_total >= 0),
  fx_rate     NUMERIC(18,8),
  rationale   TEXT,
  sap_value   NUMERIC(6,2),
  vsm_effect  NUMERIC(6,2),
  UNIQUE (run_id, security_id, ts, side)
);
CREATE INDEX IF NOT EXISTS trades_by_run ON trades (run_id, ts);

-- Monitoring & alerts
CREATE TABLE IF NOT EXISTS active_monitoring (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  portfolio_id    UUID NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
  strategy_set_id UUID NOT NULL REFERENCES portfolio_strategy_set(id) ON DELETE RESTRICT,
  activated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  is_active       BOOLEAN NOT NULL DEFAULT TRUE,
  UNIQUE (portfolio_id)
);

CREATE TABLE IF NOT EXISTS alerts (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  portfolio_id    UUID NOT NULL REFERENCES portfolios(id) ON DELETE CASCADE,
  security_id     UUID NOT NULL REFERENCES securities(id) ON DELETE CASCADE,
  strategy_id     UUID REFERENCES strategies(id) ON DELETE SET NULL,
  strategy_set_id UUID REFERENCES portfolio_strategy_set(id) ON DELETE SET NULL,
  ts              TIMESTAMPTZ NOT NULL,
  rule_name       TEXT NOT NULL,
  action_json     JSONB NOT NULL,   -- {action:'BUY', percent:..., target_weight:...}
  sap_value       NUMERIC(6,2),
  vsm_effect      NUMERIC(6,2),
  channel         alert_channel,
  status          alert_status NOT NULL DEFAULT 'QUEUED',
  rationale       TEXT,
  UNIQUE (portfolio_id, security_id, ts, rule_name)
);
CREATE INDEX IF NOT EXISTS alerts_recent_idx ON alerts (portfolio_id, ts DESC);

-- KPI goals
CREATE TABLE IF NOT EXISTS kpi_goals (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id    UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  portfolio_id UUID REFERENCES portfolios(id) ON DELETE CASCADE,
  goals_json  JSONB NOT NULL,        -- {"Sharpe":{">=":1.2}, "MaxDD":{"<=":0.2}}
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Unique constraint that uses COALESCE must be an index (expressions aren't allowed
-- in a table-level UNIQUE constraint). Create a unique index on the owner_id and
-- the coalesced portfolio_id value to enforce the intended uniqueness.
CREATE UNIQUE INDEX IF NOT EXISTS kpi_goals_owner_portfolio_unique_idx
  ON kpi_goals (owner_id, (COALESCE(portfolio_id, '00000000-0000-0000-0000-000000000000'::UUID)));
