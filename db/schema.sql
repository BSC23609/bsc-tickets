-- =====================================================================
--  BSC Ticket Management System — schema
--  Postgres (Neon).  Run once via:  npm run migrate
-- =====================================================================

CREATE TABLE IF NOT EXISTS employees (
  id            SERIAL PRIMARY KEY,
  emp_no        TEXT UNIQUE NOT NULL,
  name          TEXT NOT NULL,
  email         TEXT,
  phone         TEXT,                 -- normalised digits, e.g. 919444085016
  department    TEXT,
  job_title     TEXT,
  app_role      TEXT,
  is_admin      BOOLEAN DEFAULT FALSE,
  active        BOOLEAN DEFAULT TRUE,
  password_hash TEXT,
  must_reset    BOOLEAN DEFAULT TRUE,
  created_at    TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS locations (
  id         SERIAL PRIMARY KEY,
  name       TEXT NOT NULL,
  active     BOOLEAN DEFAULT TRUE,
  sort_order INT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS categories (
  id              SERIAL PRIMARY KEY,
  name            TEXT NOT NULL,
  has_trades      BOOLEAN DEFAULT FALSE,
  l1_emp_id       INT REFERENCES employees(id),   -- used only when has_trades=false
  l2_emp_id       INT REFERENCES employees(id),
  l3_emp_id       INT REFERENCES employees(id),
  wait_l1_l2_mins INT DEFAULT 120,                -- cooling time L1 -> L2
  wait_l2_l3_mins INT DEFAULT 120,                -- cooling time L2 -> L3
  active          BOOLEAN DEFAULT TRUE,
  sort_order      INT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS trades (
  id          SERIAL PRIMARY KEY,
  category_id INT REFERENCES categories(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  l1_emp_id   INT REFERENCES employees(id),
  active      BOOLEAN DEFAULT TRUE,
  sort_order  INT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS tickets (
  id               SERIAL PRIMARY KEY,
  ref_no           TEXT UNIQUE NOT NULL,
  requester_id     INT REFERENCES employees(id),
  category_id      INT REFERENCES categories(id),
  trade_id         INT REFERENCES trades(id),
  priority         TEXT NOT NULL DEFAULT 'Medium',
  subject          TEXT NOT NULL,
  description       TEXT,
  location_id      INT REFERENCES locations(id),
  location_text    TEXT,
  status           TEXT NOT NULL DEFAULT 'open',   -- open | in_progress | resolved | closed | reopened
  escalation_level INT NOT NULL DEFAULT 0,         -- 0 | 2 | 3
  l1_emp_id        INT REFERENCES employees(id),
  l2_emp_id        INT REFERENCES employees(id),
  l3_emp_id        INT REFERENCES employees(id),
  resolution_note  TEXT,
  raised_at        TIMESTAMPTZ DEFAULT now(),
  in_progress_at   TIMESTAMPTZ,
  escalated_l2_at  TIMESTAMPTZ,
  escalated_l3_at  TIMESTAMPTZ,
  resolved_at      TIMESTAMPTZ,
  closed_at        TIMESTAMPTZ,
  closed_auto      BOOLEAN DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS ticket_photos (
  id            SERIAL PRIMARY KEY,
  ticket_id     INT REFERENCES tickets(id) ON DELETE CASCADE,
  kind          TEXT DEFAULT 'issue',             -- issue | resolution
  file_name     TEXT,
  web_url       TEXT,
  drive_item_id TEXT,
  uploaded_at   TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS ticket_events (
  id         SERIAL PRIMARY KEY,
  ticket_id  INT REFERENCES tickets(id) ON DELETE CASCADE,
  event      TEXT,    -- raised|in_progress|escalated_l2|escalated_l3|resolved|confirmed_closed|auto_closed|reopened
  by_emp_id  INT REFERENCES employees(id),
  note       TEXT,
  at         TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_tickets_requester ON tickets(requester_id);
CREATE INDEX IF NOT EXISTS idx_tickets_status    ON tickets(status);
CREATE INDEX IF NOT EXISTS idx_tickets_l1        ON tickets(l1_emp_id);
CREATE INDEX IF NOT EXISTS idx_events_ticket     ON ticket_events(ticket_id);

-- ===================== OUTPASS / GATEPASS =====================
CREATE TABLE IF NOT EXISTS outpass_approvers (
  id         SERIAL PRIMARY KEY,
  label      TEXT NOT NULL,                  -- shown in the requester's picker (e.g. "Bakthavachalam", "HR")
  emp_id     INT REFERENCES employees(id),   -- who receives the request and approves it
  active     BOOLEAN DEFAULT TRUE,
  sort_order INT DEFAULT 0
);

-- Outpass/Gatepass routing: approver is the requester's DEPARTMENT HEAD (auto).
CREATE TABLE IF NOT EXISTS dept_approvers (
  department  TEXT PRIMARY KEY,                 -- matches employees.department (case-insensitive)
  head_emp_id INT REFERENCES employees(id),     -- the department head who approves
  active      BOOLEAN DEFAULT TRUE,
  updated_at  TIMESTAMPTZ DEFAULT now()
);

-- Small key/value store for app-wide settings (e.g. fallback approver).
CREATE TABLE IF NOT EXISTS app_settings (
  key   TEXT PRIMARY KEY,
  value TEXT
);

CREATE TABLE IF NOT EXISTS outpass_requests (
  id               SERIAL PRIMARY KEY,
  ref_no           TEXT UNIQUE NOT NULL,
  type             TEXT NOT NULL DEFAULT 'outpass',   -- outpass | gatepass
  on_duty          BOOLEAN DEFAULT FALSE,
  req_date         DATE NOT NULL,
  requester_id     INT REFERENCES employees(id),
  purpose          TEXT,
  out_time         TEXT,                              -- 'HH:MM AM/PM' display string
  in_time          TEXT,                              -- gatepass only
  approver_id      INT REFERENCES employees(id),      -- routed-to approver
  approver_label   TEXT,                              -- chosen label (for log/display)
  status           TEXT NOT NULL DEFAULT 'pending',   -- pending | approved | rejected
  actioned_by_id   INT REFERENCES employees(id),
  actioned_by_name TEXT,
  actioned_at      TIMESTAMPTZ,
  reject_reason    TEXT,
  pdf_token        TEXT,                              -- unguessable token for the public download link
  created_at       TIMESTAMPTZ DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_outpass_requester ON outpass_requests(requester_id);
CREATE INDEX IF NOT EXISTS idx_outpass_approver  ON outpass_requests(approver_id);
CREATE INDEX IF NOT EXISTS idx_outpass_status    ON outpass_requests(status);

-- ===================== OUTPASS: manager-on-leave routing =====================
ALTER TABLE dept_approvers    ADD COLUMN IF NOT EXISTS leave_cover_emp_id INT REFERENCES employees(id);  -- per-dept leave cover (optional)
ALTER TABLE outpass_requests  ADD COLUMN IF NOT EXISTS manager_on_leave BOOLEAN DEFAULT FALSE;            -- requester flagged head as on leave
ALTER TABLE outpass_requests  ADD COLUMN IF NOT EXISTS action_token TEXT;                                 -- one-tap WhatsApp approve/reject token

-- ===================== TICKET ROUTING (pattern + L1 pool + holidays) =====================
-- pattern: 'assign' = L2 receives & assigns an L1 from the pool;  'direct' = straight to a single L1 (no L2).
ALTER TABLE categories ADD COLUMN IF NOT EXISTS pattern              TEXT DEFAULT 'assign';
ALTER TABLE categories ADD COLUMN IF NOT EXISTS wait_unassigned_mins INT  DEFAULT 60;   -- A: nudge L2 until they assign
ALTER TABLE categories ADD COLUMN IF NOT EXISTS wait_cycle_mins      INT  DEFAULT 120;  -- A: L1+L2 cycle after assign · B: L1 cycle
ALTER TABLE categories ADD COLUMN IF NOT EXISTS wait_l3_mins         INT  DEFAULT 240;  -- A: include L3 from this point (if L3 set)

-- L1 candidates an L2 can assign a ticket to (Pattern A).
CREATE TABLE IF NOT EXISTS category_l1_pool (
  category_id INT REFERENCES categories(id) ON DELETE CASCADE,
  emp_id      INT REFERENCES employees(id) ON DELETE CASCADE,
  PRIMARY KEY (category_id, emp_id)
);

-- Ticket assignment + reminder tracking (new escalation engine).
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS assigned_at      TIMESTAMPTZ;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS assigned_by_id   INT REFERENCES employees(id);
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS last_reminder_at TIMESTAMPTZ;

-- Working-calendar holidays (timers pause on these dates, like Sundays).
CREATE TABLE IF NOT EXISTS holidays (
  d     DATE PRIMARY KEY,
  label TEXT
);
INSERT INTO holidays(d,label) VALUES
  ('2026-08-15','Independence Day'),
  ('2026-09-14','Holiday'),
  ('2026-10-02','Gandhi Jayanti'),
  ('2026-10-19','Holiday'),
  ('2026-11-08','Holiday')
ON CONFLICT (d) DO NOTHING;

-- ===================== EXPENSE REIMBURSEMENT =====================
ALTER TABLE employees ADD COLUMN IF NOT EXISTS expense_category TEXT;   -- 'CAT1' | 'CAT2' (NULL = CAT2)

-- Admin-editable policy numbers (per-km rates + daily category limits).
CREATE TABLE IF NOT EXISTS expense_policy (
  key   TEXT PRIMARY KEY,
  value NUMERIC NOT NULL
);

CREATE TABLE IF NOT EXISTS expense_submissions (
  id             SERIAL PRIMARY KEY,
  ref_no         TEXT UNIQUE NOT NULL,
  employee_id    INT REFERENCES employees(id),
  form_type      TEXT NOT NULL,                       -- conveyance | outstation | misc
  period         TEXT,                                -- YYYY-MM (the travel month)
  payload        JSONB NOT NULL DEFAULT '{}'::jsonb,  -- entries/trips/items (+ per-line bill refs)
  total_amount   NUMERIC NOT NULL DEFAULT 0,
  status         TEXT NOT NULL DEFAULT 'draft',       -- draft | pending | approved | rejected | generated
  flags          JSONB,                               -- over-limit notes for HR
  reviewed_by_id INT REFERENCES employees(id),
  reviewed_by_name TEXT,
  reviewed_at    TIMESTAMPTZ,
  review_note    TEXT,
  pdf_token      TEXT,                                -- public download token
  pdf_url        TEXT,                                -- OneDrive webUrl once saved
  created_at     TIMESTAMPTZ DEFAULT now(),
  updated_at     TIMESTAMPTZ DEFAULT now(),
  submitted_at   TIMESTAMPTZ
);

-- Local Conveyance → Reporting Manager approval (one-tap WhatsApp).
ALTER TABLE employees           ADD COLUMN IF NOT EXISTS reporting_manager_emp_id INT REFERENCES employees(id);
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS approver_emp_id          INT REFERENCES employees(id);
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS action_token             TEXT;

-- Payment-approval chain: HR review → chosen final approver → accounts.
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS hr_by_id          INT REFERENCES employees(id);
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS hr_by_name        TEXT;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS hr_at             TIMESTAMPTZ;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS final_approver_id INT REFERENCES employees(id);
-- Offline settlement: big payments the person gets signed by management physically and hands to accounts.
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS settled_offline_at      TIMESTAMPTZ;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS settled_offline_by_name TEXT;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS final_by_name     TEXT;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS final_at          TIMESTAMPTZ;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS return_reason     TEXT;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS return_stage      TEXT;

-- Seed the approval-chain config once (best-effort, by known emp_no; admin can edit).
INSERT INTO app_settings(key, value)
SELECT 'expense_chain', json_build_object(
  'hr_approver_ids',    COALESCE((SELECT json_agg(id) FROM employees WHERE emp_no = 'BSC/125'), '[]'::json),
  'final_approver_ids', COALESCE((SELECT json_agg(id) FROM employees WHERE emp_no IN ('BSC/017','CMD','CEO')), '[]'::json),
  'accounts_email',     'accounts@bharatsteels.in',
  'accounts_notify_id', NULL
)::text
WHERE NOT EXISTS (SELECT 1 FROM app_settings WHERE key = 'expense_chain');

-- Per-trip Local Conveyance approval (each trip → reporting manager one-tap).
CREATE TABLE IF NOT EXISTS conveyance_trips (
  id              SERIAL PRIMARY KEY,
  employee_id     INT  NOT NULL REFERENCES employees(id),
  period          TEXT NOT NULL,                    -- 'YYYY-MM'
  trip_date       DATE NOT NULL,
  from_loc        TEXT,
  to_loc          TEXT,
  purpose         TEXT,
  vehicle         TEXT NOT NULL DEFAULT 'bike',
  km              NUMERIC NOT NULL DEFAULT 0,
  rate            NUMERIC NOT NULL DEFAULT 0,
  amount          NUMERIC NOT NULL DEFAULT 0,
  status          TEXT NOT NULL DEFAULT 'pending',  -- pending | approved | rejected
  approver_emp_id INT REFERENCES employees(id),
  approver_name   TEXT,
  reviewed_at     TIMESTAMPTZ,
  reject_reason   TEXT,
  action_token    TEXT,
  logged_at       TIMESTAMPTZ NOT NULL DEFAULT now(),   -- first logged (drives late-flag)
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_conv_trips_emp_period ON conveyance_trips(employee_id, period);
CREATE INDEX IF NOT EXISTS idx_conv_trips_token      ON conveyance_trips(action_token);

-- ===================== OVERTIME (OT) =====================
-- Production & Dispatch staff log OT by entering only the END time (shift ends 19:00).
-- Amount = Rs.50 per completed half-hour after 19:00 (see lib/ot.js). One entry per person per day.
CREATE TABLE IF NOT EXISTS ot_entries (
  id              SERIAL PRIMARY KEY,
  employee_id     INT  NOT NULL REFERENCES employees(id),
  department      TEXT,                              -- snapshot: Production | Dispatch
  period          TEXT NOT NULL,                     -- 'YYYY-MM'
  ot_date         DATE NOT NULL,
  end_time        TEXT NOT NULL,                     -- 'HH:MM' 24h
  ot_minutes      INT  NOT NULL DEFAULT 0,
  hours           NUMERIC NOT NULL DEFAULT 0,
  amount          NUMERIC NOT NULL DEFAULT 0,
  status          TEXT NOT NULL DEFAULT 'draft',     -- draft|pending|approved|rejected|hr_verified|mgmt_approved|paid
  is_late         BOOLEAN NOT NULL DEFAULT FALSE,    -- logged >24h after the OT day
  approver_emp_id INT REFERENCES employees(id),
  approver_name   TEXT,
  reviewed_at     TIMESTAMPTZ,
  reject_reason   TEXT,
  action_token    TEXT,
  logged_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE(employee_id, ot_date)
);
CREATE INDEX IF NOT EXISTS idx_ot_emp_period ON ot_entries(employee_id, period);
CREATE INDEX IF NOT EXISTS idx_ot_token      ON ot_entries(action_token);
CREATE INDEX IF NOT EXISTS idx_ot_status     ON ot_entries(status);

-- Monthly OT batch: HR consolidates verified OT for a period and pushes it to Management.
CREATE TABLE IF NOT EXISTS ot_batches (
  id            SERIAL PRIMARY KEY,
  period        TEXT NOT NULL,                       -- 'YYYY-MM'
  status        TEXT NOT NULL DEFAULT 'mgmt_pending',-- mgmt_pending | approved | rejected | sent_accounts
  entry_count   INT NOT NULL DEFAULT 0,
  emp_count     INT NOT NULL DEFAULT 0,
  total_amount  NUMERIC NOT NULL DEFAULT 0,
  generated_by  INT REFERENCES employees(id),
  generated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  mgmt_emp_id   INT REFERENCES employees(id),
  mgmt_name     TEXT,
  reviewed_at   TIMESTAMPTZ,
  reject_reason TEXT,
  sent_accounts_at TIMESTAMPTZ,
  action_token  TEXT
);
ALTER TABLE ot_entries ADD COLUMN IF NOT EXISTS batch_id INT REFERENCES ot_batches(id);
CREATE INDEX IF NOT EXISTS idx_ot_batch ON ot_entries(batch_id);
-- Per-employee switch: does this person's conveyance need reporting-manager approval? (default yes)
ALTER TABLE employees ADD COLUMN IF NOT EXISTS conveyance_needs_manager BOOLEAN NOT NULL DEFAULT TRUE;
CREATE INDEX IF NOT EXISTS idx_exp_emp    ON expense_submissions(employee_id);
CREATE INDEX IF NOT EXISTS idx_exp_status ON expense_submissions(status);
CREATE INDEX IF NOT EXISTS idx_exp_form   ON expense_submissions(form_type);

-- Standard ticket categories + trades (names only; assign L1/L2 handlers in Admin → Categories).
INSERT INTO categories(name, has_trades, pattern, sort_order)
SELECT v.name, TRUE, 'assign', v.so FROM (VALUES
  ('IT and Systems', 10), ('SAP', 20), ('HR', 30)
) AS v(name, so)
WHERE NOT EXISTS (SELECT 1 FROM categories);

INSERT INTO trades(category_id, name, sort_order)
SELECT c.id, t.name, t.so FROM categories c
JOIN (VALUES
  ('IT and Systems','Network / WiFi',1),
  ('IT and Systems','Server',2),
  ('IT and Systems','Device Issue',3),
  ('IT and Systems','Printer Issue',4),
  ('IT and Systems','Telephone',5),
  ('SAP','New Query Report',1),
  ('SAP','Issue with Existing Query',2),
  ('SAP','SO Modification',3),
  ('HR','Attendance Regularisation',1),
  ('HR','Conveyance / Reimbursement',2),
  ('HR','PF / ESI',3)
) AS t(cat,name,so) ON lower(c.name)=lower(t.cat)
WHERE NOT EXISTS (SELECT 1 FROM trades);

-- Self-tickets: a person logs a task for themselves (often delegated by CMD/CEO).
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS is_self         BOOLEAN DEFAULT FALSE;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS requested_by_id INT REFERENCES employees(id);

-- Designated outpass approvers can't approve their own passes — route theirs to HR (the fallback approver).
ALTER TABLE employees ADD COLUMN IF NOT EXISTS outpass_via_hr BOOLEAN NOT NULL DEFAULT FALSE;

-- Location-based handler assignment for a trade (e.g. Maintenance → Electrical).
-- When a trade is location_based: the ticket's location is mandatory and the L1 is
-- looked up per location; the trade's own l1_emp_id acts as the fallback.
ALTER TABLE trades ADD COLUMN IF NOT EXISTS location_based BOOLEAN NOT NULL DEFAULT FALSE;
CREATE TABLE IF NOT EXISTS trade_location_l1 (
  id          SERIAL PRIMARY KEY,
  trade_id    INT NOT NULL REFERENCES trades(id)    ON DELETE CASCADE,
  location_id INT NOT NULL REFERENCES locations(id) ON DELETE CASCADE,
  l1_emp_id   INT REFERENCES employees(id),
  UNIQUE(trade_id, location_id)
);
CREATE INDEX IF NOT EXISTS idx_trade_loc ON trade_location_l1(trade_id);

-- Self-ticket "Requested by" can also be a company/site (not just an employee).
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS requested_by_label TEXT;
INSERT INTO app_settings(key,value)
  VALUES ('requester_groups', E'Crayon\nMetfraa Office\nMetfraa Factory\nG2')
  ON CONFLICT(key) DO NOTHING;

-- Per-employee gate for the "Raise for myself" (self-task) feature. Off by default.
ALTER TABLE employees ADD COLUMN IF NOT EXISTS can_self_raise BOOLEAN NOT NULL DEFAULT FALSE;
-- Per-employee access to restricted launcher apps (qms, dispatch). {} = no restricted apps granted.
ALTER TABLE employees ADD COLUMN IF NOT EXISTS app_access JSONB NOT NULL DEFAULT '{}'::jsonb;

-- Per-ticket token for the requester's one-tap WhatsApp actions (confirm-close / reopen).
-- Rotated on every resolve, so an old resolved message's buttons stop working after a re-resolve.
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS confirm_token TEXT;
CREATE INDEX IF NOT EXISTS idx_tickets_confirm_token ON tickets(confirm_token);

-- Per-employee scoped daily reports: each subscriber gets a report filtered to the
-- categories / trades they care about. Empty scope or no tickets that day = nothing sent.
CREATE TABLE IF NOT EXISTS report_subscriptions (
  employee_id  INT PRIMARY KEY REFERENCES employees(id) ON DELETE CASCADE,
  enabled      BOOLEAN NOT NULL DEFAULT TRUE,
  category_ids INT[] NOT NULL DEFAULT '{}',
  trade_ids    INT[] NOT NULL DEFAULT '{}'
);

-- ===== Genset (DG) daily logs =====
CREATE TABLE IF NOT EXISTS gensets (
  id SERIAL PRIMARY KEY,
  name TEXT NOT NULL,
  kva TEXT,
  active BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order INT NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
-- seed DG-1 / DG-2 only when the table is empty (safe to re-run)
INSERT INTO gensets (name, kva, sort_order)
SELECT v.name, v.kva, v.so
FROM (VALUES ('DG-1','42 kVA',1), ('DG-2','125 kVA',2)) AS v(name, kva, so)
WHERE NOT EXISTS (SELECT 1 FROM gensets);

CREATE TABLE IF NOT EXISTS genset_logs (
  id SERIAL PRIMARY KEY,
  genset_id INT NOT NULL REFERENCES gensets(id),
  log_date DATE NOT NULL,
  start_hrs NUMERIC(10,1) NOT NULL,
  stop_hrs  NUMERIC(10,1) NOT NULL,
  running_hrs NUMERIC(10,1) NOT NULL,
  fuel_added NUMERIC(10,1),
  load_pct   NUMERIC(6,1),
  e_oil TEXT,
  c_oil TEXT,
  remarks TEXT,
  recorded_by INT REFERENCES employees(id),
  recorded_by_name TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_genset_logs_genset_date ON genset_logs(genset_id, log_date);

-- ===== External / vendor support hold (pauses reminders until a working-hours ETA) =====
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS external_hold   BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS external_hours  NUMERIC(6,1);
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS reminders_off   BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS external_set_at TIMESTAMPTZ;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS external_reason TEXT;
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS external_count  INT NOT NULL DEFAULT 0;

-- Conveyance: mark which claim (submission ref) a trip was included in, so a month
-- can stay open after approval and new trips form an additional claim without re-claiming paid ones.
ALTER TABLE conveyance_trips ADD COLUMN IF NOT EXISTS claim_ref TEXT;
CREATE INDEX IF NOT EXISTS idx_ctrips_claim ON conveyance_trips(claim_ref);

-- Optional manual override for which CMD-report month a claim lands in (mainly ad-hoc misc).
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS report_period_override TEXT;

-- Accounts "mark as paid" step (drives the misc report bucket).
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS paid_at TIMESTAMPTZ;
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS paid_by_name TEXT;

-- Urgent / standalone (out-of-cycle) claims: run the full HR→final chain, but are EXCLUDED from the
-- monthly consolidated accounts report and instead get their own accounts email on final approval.
ALTER TABLE expense_submissions ADD COLUMN IF NOT EXISTS standalone BOOLEAN DEFAULT FALSE;

-- ===================== OUTPASS/GATEPASS: return tracking & overstay monitoring =====================
-- Gatepasses declare an expected return (in_time) but nothing recorded the ACTUAL return, so
-- overstays and never-logged returns were both invisible. These columns close that gap.
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS returned_at       TIMESTAMPTZ;                 -- actual return (server clock)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS hr_alert_at       TIMESTAMPTZ;                 -- HR overdue alert delivered (separate from approver)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS requester_reminder_at TIMESTAMPTZ;             -- reminder to the requester to log their return (once)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_token      TEXT;                        -- one-tap "I'm Back" link token (requester reminder)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS returned_via      TEXT;                        -- 'gps' | 'admin' | 'approver'
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS returned_by_id    INT REFERENCES employees(id);-- who marked it (admin/approver override)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_verified   BOOLEAN DEFAULT FALSE;       -- TRUE only if inside the geofence
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_lat        DOUBLE PRECISION;            -- GPS audit
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_lng        DOUBLE PRECISION;
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_accuracy_m DOUBLE PRECISION;
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS return_distance_m DOUBLE PRECISION;            -- metres from gate at scan
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS overdue_alert_at  TIMESTAMPTZ;                 -- when the overdue WhatsApp fired (dedupe)
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS expected_back_at  TIMESTAMPTZ;                 -- in_time resolved to a timestamp, set on approve

CREATE INDEX IF NOT EXISTS idx_outpass_open ON outpass_requests(returned_at) WHERE returned_at IS NULL;

-- ===================== OUTPASS: per-employee approver (primary + backup) =====================
-- Each employee can have their OWN outpass approver, assigned individually rather than by
-- department. The backup is used when the requester ticks "my approver is absent" (reusing the
-- existing on-leave toggle). If neither is set, routing falls back to the department-head chain.
ALTER TABLE employees ADD COLUMN IF NOT EXISTS outpass_approver_id        INT REFERENCES employees(id);  -- primary
ALTER TABLE employees ADD COLUMN IF NOT EXISTS outpass_backup_approver_id INT REFERENCES employees(id);  -- backup (when primary absent)

-- WhatsApp delivery log: every WATI send attempt + outcome, so silent failures are visible.
CREATE TABLE IF NOT EXISTS wa_log (
  id         SERIAL PRIMARY KEY,
  phone      TEXT,
  template   TEXT,
  result     TEXT NOT NULL,     -- sent | declined | no_phone | http_error | error | skipped
  detail     TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_wa_log_created ON wa_log(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_wa_log_result  ON wa_log(result);

-- Maintenance approval gate: maintenance tickets pause for a gatekeeper (Mathan) before routing.
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS maint_gate       TEXT;   -- null | pending | approved | rejected
ALTER TABLE tickets ADD COLUMN IF NOT EXISTS maint_gate_token TEXT;

-- Password reset via WhatsApp OTP (people forget their passwords; this lets them self-serve).
CREATE TABLE IF NOT EXISTS password_otps (
  id          SERIAL PRIMARY KEY,
  employee_id INT NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  otp_hash    TEXT NOT NULL,
  expires_at  TIMESTAMPTZ NOT NULL,
  attempts    INT NOT NULL DEFAULT 0,
  used        BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_password_otps_emp ON password_otps(employee_id, used, expires_at);

-- Labour (daily-wage) overtime, posted by HR on their behalf (labourers have no logins).
-- Same rate as staff OT: Rs.50 per half hour. HR can post per-day or a whole month at once.
CREATE TABLE IF NOT EXISTS labour_ot (
  id              SERIAL PRIMARY KEY,
  labour_name     TEXT NOT NULL,
  ot_date         DATE NOT NULL,
  period          TEXT NOT NULL,                 -- YYYY-MM
  hours           NUMERIC(5,2) NOT NULL,
  amount          INT NOT NULL,
  entered_by_id   INT REFERENCES employees(id),
  entered_by_name TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_labour_ot_period ON labour_ot(period);

-- Labour Payments module: company (BSC/G2) separation + monthly approval cycle.
ALTER TABLE labour_ot ADD COLUMN IF NOT EXISTS company TEXT NOT NULL DEFAULT 'BSC';

-- Shed B shearing: Rs.50 per day extra (tiresome work). One row per labour per month (days count).
CREATE TABLE IF NOT EXISTS labour_shearing (
  id              SERIAL PRIMARY KEY,
  company         TEXT NOT NULL,
  labour_name     TEXT NOT NULL,
  days            NUMERIC(5,1) NOT NULL,
  amount          INT NOT NULL,                  -- days * 50
  period          TEXT NOT NULL,                 -- YYYY-MM
  entered_by_id   INT REFERENCES employees(id),
  entered_by_name TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_labour_shearing_cp ON labour_shearing(company, period);
CREATE INDEX IF NOT EXISTS idx_labour_ot_cp ON labour_ot(company, period);

-- Monthly batch status per company: draft -> pending_mgmt -> approved.
CREATE TABLE IF NOT EXISTS labour_period (
  id                 SERIAL PRIMARY KEY,
  company            TEXT NOT NULL,
  period             TEXT NOT NULL,              -- YYYY-MM
  status             TEXT NOT NULL DEFAULT 'draft',
  ot_total           INT NOT NULL DEFAULT 0,
  shearing_total     INT NOT NULL DEFAULT 0,
  submitted_at       TIMESTAMPTZ,
  submitted_by_name  TEXT,
  mgmt_at            TIMESTAMPTZ,
  mgmt_by_name       TEXT,
  accounts_sent_at   TIMESTAMPTZ,
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE(company, period)
);

-- Labour payments: capture an employee/labour code alongside the name.
ALTER TABLE labour_ot ADD COLUMN IF NOT EXISTS labour_code TEXT;
ALTER TABLE labour_shearing ADD COLUMN IF NOT EXISTS labour_code TEXT;

-- Shearing: track the work date too (report stays consolidated, date is for entry only).
ALTER TABLE labour_shearing ADD COLUMN IF NOT EXISTS sh_date DATE;

-- Labour payments: OT and Shearing are submitted/approved separately.
ALTER TABLE labour_period ADD COLUMN IF NOT EXISTS ot_status       TEXT NOT NULL DEFAULT 'draft';
ALTER TABLE labour_period ADD COLUMN IF NOT EXISTS shearing_status TEXT NOT NULL DEFAULT 'draft';

-- Tracks which employees' consolidated monthly report was already emailed to accounts (no double-send).
CREATE TABLE IF NOT EXISTS payment_run_sent (
  id             SERIAL PRIMARY KEY,
  period         TEXT NOT NULL,
  employee_id    INT NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  total          INT NOT NULL DEFAULT 0,
  accounts_email TEXT,
  sent_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  sent_by        TEXT,
  UNIQUE(period, employee_id)
);

-- Send to Accounts: records when a company's expense/OT/shearing reports were emailed to accounts.
CREATE TABLE IF NOT EXISTS accounts_send (
  id        SERIAL PRIMARY KEY,
  period    TEXT NOT NULL,
  company   TEXT NOT NULL,            -- 'BSC' | 'G2'
  kind      TEXT NOT NULL,            -- 'expense' | 'ot' | 'shearing'
  total     INT NOT NULL DEFAULT 0,
  email     TEXT,
  sent_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  sent_by   TEXT,
  UNIQUE(period, company, kind)
);

-- Accounts portal: labour OT/shearing get a per-entry paid stamp (expense + staff OT already have one).
ALTER TABLE labour_ot       ADD COLUMN IF NOT EXISTS paid_at TIMESTAMPTZ;
ALTER TABLE labour_shearing ADD COLUMN IF NOT EXISTS paid_at TIMESTAMPTZ;

-- Outpass/gatepass: Keka permission-proof screenshot (required when NOT on-duty). Stored as a data URL.
ALTER TABLE outpass_requests ADD COLUMN IF NOT EXISTS keka_proof TEXT;

-- ============================================================
-- Canteen register (restricted app 'canteen'). Daily canteen/pantry purchases
-- (Perumal Supermarket bills): one row per date + item. Monthly print, category
-- summary and a "Canteen Log.xlsx" mirror on the hr@ OneDrive are built from these.
-- ============================================================
CREATE TABLE IF NOT EXISTS canteen_categories (
  name        TEXT PRIMARY KEY,
  sort_order  INT NOT NULL DEFAULT 0
);
INSERT INTO canteen_categories (name, sort_order) VALUES
  ('BEVERAGE',1),('CLEANING ITEMS',2),('CROCKERY / CUTLERY',3),('KITCHEN GROCERIES',4),('OTHER',5),
  ('PERSONAL HYGIENE',6),('POOJA ITEMS',7),('SNACKS',8),('STATIONERY',9),('VEGETABLES',10)
ON CONFLICT (name) DO NOTHING;

CREATE TABLE IF NOT EXISTS canteen_items (
  id          SERIAL PRIMARY KEY,
  name        TEXT NOT NULL UNIQUE,          -- stored upper-case, single-spaced
  category    TEXT NOT NULL DEFAULT 'OTHER',
  rate        NUMERIC(12,2) NOT NULL DEFAULT 0,  -- last unit price, used to pre-fill the amount
  sort_order  INT NOT NULL DEFAULT 0,        -- print order
  hidden      BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS canteen_entries (
  entry_date       DATE NOT NULL,
  item_id          INT NOT NULL REFERENCES canteen_items(id) ON DELETE CASCADE,
  qty              NUMERIC(12,3) NOT NULL DEFAULT 0,
  amount           NUMERIC(12,2) NOT NULL DEFAULT 0,
  updated_by       INT REFERENCES employees(id) ON DELETE SET NULL,
  updated_by_name  TEXT,
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (entry_date, item_id)
);
CREATE INDEX IF NOT EXISTS idx_canteen_entries_date ON canteen_entries(entry_date);

CREATE TABLE IF NOT EXISTS canteen_cook_salary (
  month   TEXT PRIMARY KEY,                  -- 'YYYY-MM'
  amount  NUMERIC(12,2) NOT NULL DEFAULT 0
);

-- Bill-photo uploads. A photo can be read right away ('read now') or parked for later
-- ('pending') and read/posted by an admin from the Pending bills list. parsed_json holds
-- the OCR result { date, lines[] } once read; once its entries are saved -> 'posted'.
CREATE TABLE IF NOT EXISTS canteen_uploads (
  id            SERIAL PRIMARY KEY,
  status        TEXT NOT NULL DEFAULT 'pending',   -- pending | parsed | posted
  note          TEXT,
  drive_url     TEXT,                              -- OneDrive web link to the stored photo (best-effort)
  image_b64     TEXT,                              -- the photo (data URL) while pending, so it can be read later; cleared once posted
  parsed_json   JSONB,                             -- { date, lines:[{name,qty,amount}] }
  posted_date   DATE,                              -- the date its entries were filed under
  uploaded_by   INT REFERENCES employees(id) ON DELETE SET NULL,
  uploaded_by_name TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_canteen_uploads_status ON canteen_uploads(status);

-- ============================================================
-- Canteen stores: the existing data is the Perumal supermarket; a second
-- "vegetable" store runs in parallel with the same structure. All existing
-- rows default to 'perumal' so nothing moves. (idempotent — safe to re-run)
-- ============================================================
ALTER TABLE canteen_items       ADD COLUMN IF NOT EXISTS store TEXT NOT NULL DEFAULT 'perumal';
ALTER TABLE canteen_entries     ADD COLUMN IF NOT EXISTS store TEXT NOT NULL DEFAULT 'perumal';
ALTER TABLE canteen_cook_salary ADD COLUMN IF NOT EXISTS store TEXT NOT NULL DEFAULT 'perumal';
ALTER TABLE canteen_uploads     ADD COLUMN IF NOT EXISTS store TEXT NOT NULL DEFAULT 'perumal';
-- item names are unique PER STORE now (was a global UNIQUE(name))
ALTER TABLE canteen_items DROP CONSTRAINT IF EXISTS canteen_items_name_key;
CREATE UNIQUE INDEX IF NOT EXISTS canteen_items_store_name ON canteen_items(store, name);
-- cook salary keyed per (store, month) now (was PK(month))
ALTER TABLE canteen_cook_salary DROP CONSTRAINT IF EXISTS canteen_cook_salary_pkey;
CREATE UNIQUE INDEX IF NOT EXISTS canteen_cook_store_month ON canteen_cook_salary(store, month);
CREATE INDEX IF NOT EXISTS idx_canteen_entries_store ON canteen_entries(store, entry_date);
CREATE INDEX IF NOT EXISTS idx_canteen_items_store   ON canteen_items(store, sort_order, name);

-- ============================================================
-- Faster "List" tab: the slim list filters tickets by handler (l1_emp_id) and
-- a date range, newest first. A composite index lets Postgres seek straight to
-- one handler's tickets already ordered by date, so a wide range stays fast
-- even for a handler with many tickets. (idempotent — safe to re-run)
-- ============================================================
CREATE INDEX IF NOT EXISTS idx_tickets_l1_raised ON tickets(l1_emp_id, raised_at DESC);
CREATE INDEX IF NOT EXISTS idx_tickets_raised    ON tickets(raised_at DESC);

-- ============================================================
-- Sunday "Approval for Work" (overtime work approval) — a request with a team
-- list and a 3-stage sign-off: Approve -> Checked By -> Authorized Signatory.
-- Employees are picked from the directory; labour are free-text. (idempotent)
-- ============================================================
CREATE TABLE IF NOT EXISTS work_approvals (
  id               SERIAL PRIMARY KEY,
  ref_no           TEXT UNIQUE NOT NULL,
  place            TEXT NOT NULL DEFAULT 'BSC',            -- 'BSC' (Bharat 001) or 'G2' (Salem 1001)
  work_date        DATE NOT NULL,
  work_time        TEXT,
  nature           TEXT NOT NULL,
  team_emp         JSONB NOT NULL DEFAULT '[]'::jsonb,     -- [{emp_id,name,designation,adjust}]
  team_labour      JSONB NOT NULL DEFAULT '[]'::jsonb,     -- [{name,designation,adjust}]
  status           TEXT NOT NULL DEFAULT 'pending_approve', -- pending_approve|pending_check|pending_authorize|approved|rejected
  raised_by_id     INTEGER,
  raised_by_name   TEXT,
  approve_by_id    INTEGER, approve_by_name   TEXT, approve_at   TIMESTAMPTZ,
  check_by_id      INTEGER, check_by_name     TEXT, check_at     TIMESTAMPTZ,
  authorize_by_id  INTEGER, authorize_by_name TEXT, authorize_at TIMESTAMPTZ,
  reject_reason    TEXT, reject_stage TEXT,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_work_approvals_status ON work_approvals(status, work_date DESC);
CREATE INDEX IF NOT EXISTS idx_work_approvals_raiser ON work_approvals(raised_by_id, created_at DESC);
-- one-tap WhatsApp action link for Approval for Work (rotated each stage)
ALTER TABLE work_approvals ADD COLUMN IF NOT EXISTS action_token TEXT;
CREATE INDEX IF NOT EXISTS idx_work_approvals_token ON work_approvals(action_token);
-- stable token for the approved work slip PDF (download link sent to the requester)
ALTER TABLE work_approvals ADD COLUMN IF NOT EXISTS pdf_token TEXT;
CREATE INDEX IF NOT EXISTS idx_work_approvals_pdf ON work_approvals(pdf_token);
-- Nov 2026: the final-authorize stage was removed — HR verification is now the final step. Any request
-- left waiting at the old authorize stage (HR already verified) is now approved; give it a slip token
-- so its slip downloads. Idempotent: once none remain this updates zero rows.
UPDATE work_approvals SET status='approved',
       pdf_token = COALESCE(pdf_token, md5(random()::text || id::text || clock_timestamp()::text)),
       updated_at = now()
 WHERE status = 'pending_authorize';

-- Dec 2026: temporary handler coverage — tickets for Nagasubramanian (BSC/136) and Mohan (TECH)
-- are covered by Bakthavachalam (BSC/006) until cleared via the admin /cover endpoint. Seed once;
-- DO NOTHING so any later admin change (set/clear) is preserved across deploys.
INSERT INTO app_settings(key, value)
VALUES ('ticket_handler_cover', '{"BSC/136":"BSC/006","TECH":"BSC/006"}')
ON CONFLICT (key) DO NOTHING;
