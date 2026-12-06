-- ============================================================================
-- TransactVault schema (CAR-forms revision)
--
-- Graph-first design:
--   (user)-[works_at]->(brokerage)
--   (user)-[owns]->(transaction)
--   (brokerage)-[has_transaction]->(transaction)
--   (transaction)-[has_item]->(checklist_item)
--   (transaction)-[has_document]->(document)
--   (checklist_item)-[has_document]->(document)         (per-item link)
--   (user)-[uploaded]->(document)
--   (document)-[version_of]->(document)                  (version history)
--
-- All tables SCHEMAFULL. RecordId is the canonical key type — never parse,
-- concatenate, or interpolate record IDs as strings.
--
-- Every DEFINE uses OVERWRITE so re-running this script in place updates
-- existing definitions (ASSERT clauses, defaults, types, etc.) instead of
-- being ignored. The boot loop in `src/db/mod.rs` runs this on every start.
--
-- This is a single-pass, fresh-load schema: the app is pre-production, so
-- there is no legacy data to migrate. Each table is DEFINED once with its
-- final types/defaults/ASSERTs. To wipe and reload, boot with
-- `DEV_RESET_ON_BOOT=yes-destroy-all-data` (drops every table, then this
-- script recreates them empty). If/when real data exists, reintroduce a
-- relax → backfill → lock migration pass before tightening any field.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Brokerage
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE brokerage SCHEMAFULL;
DEFINE FIELD OVERWRITE name       ON brokerage TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE city       ON brokerage TYPE option<string>;
DEFINE FIELD OVERWRITE state      ON brokerage TYPE string DEFAULT "CA";
-- `plan` carries the tier slug the brokerage is subscribed to (e.g.
-- "starter", "pro"). Tiers are admin-managed now, so the old strict
-- ASSERT is gone — validation lives at the app layer against the
-- `tier` table.
DEFINE FIELD OVERWRITE plan       ON brokerage TYPE string DEFAULT "trial";
-- Stripe wiring. Set at first subscribe; persists across re-subs so
-- we keep one Customer object per brokerage and Stripe's invoice
-- history stays continuous.
DEFINE FIELD OVERWRITE stripe_customer_id     ON brokerage TYPE option<string>;
DEFINE FIELD OVERWRITE stripe_subscription_id ON brokerage TYPE option<string>;
-- Mirror of the Stripe subscription state. Source of truth is Stripe;
-- webhooks keep this current.
--   trialing      — inside the 14-day free trial, no card charge yet
--   active        — paid, in good standing
--   past_due      — payment failed; Stripe will retry
--   canceling     — user clicked cancel, still inside the paid window
--                   (`cancel_at` set); read/write still allowed
--   wind_down     — paid window ended; read-only 60-day grace before
--                   admin-driven purge; `wind_down_purge_at` set
--   none          — never subscribed
DEFINE FIELD OVERWRITE subscription_status    ON brokerage TYPE option<string>;
DEFINE FIELD OVERWRITE current_period_end     ON brokerage TYPE option<datetime>;
DEFINE FIELD OVERWRITE cancel_at              ON brokerage TYPE option<datetime>;
DEFINE FIELD OVERWRITE wind_down_purge_at     ON brokerage TYPE option<datetime>;
-- Super-admin override. When true, the brokerage skips every billing
-- gate: no Stripe Subscribe is required, transaction/user limits are
-- ignored, and the read-only wind_down gate doesn't apply. Toggled
-- from /admin/brokerages by a super-admin; audited as
-- `brokerage_comp_granted` / `brokerage_comp_revoked`.
DEFINE FIELD OVERWRITE is_complimentary       ON brokerage TYPE bool DEFAULT false;
-- Card-free trial clock. Set when the brokerage creates its FIRST
-- transaction, not at signup: an account that signs up and looks around
-- should not burn its trial before anyone has tried the product. NONE
-- means "hasn't started yet", which is why the gate treats it as open.
DEFINE FIELD OVERWRITE trial_started_at        ON brokerage TYPE option<datetime>;

-- ----------------------------------------------------------------------------
-- Tier — pricing plan definitions managed from the super-admin UI.
-- Each tier mirrors a Stripe Product + Price pair; the slug is the
-- stable identifier referenced from `brokerage.plan`. Price changes
-- create a new Stripe Price (Prices are immutable); the old one stays
-- attached to existing subscribers until they next renew.
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE tier SCHEMAFULL;
DEFINE FIELD OVERWRITE slug                    ON tier TYPE string
    ASSERT string::len($value) >= 1 AND $value = string::lowercase($value);
DEFINE FIELD OVERWRITE name                    ON tier TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE description             ON tier TYPE string DEFAULT "";
DEFINE FIELD OVERWRITE feature_bullets         ON tier TYPE array<string> DEFAULT [];
DEFINE FIELD OVERWRITE price_cents             ON tier TYPE int DEFAULT 0 ASSERT $value >= 0;
DEFINE FIELD OVERWRITE stripe_product_id       ON tier TYPE option<string>;
DEFINE FIELD OVERWRITE stripe_price_id         ON tier TYPE option<string>;
DEFINE FIELD OVERWRITE stripe_overage_price_id ON tier TYPE option<string>;
-- Product ids this tier carried before each "Re-link to Stripe". Relink
-- creates fresh Products/Prices and points the tier at them, but every
-- subscription that already exists keeps referencing the old ones, and
-- `brokerage.plan` is resolved from the subscription's Product. Keeping
-- the history lets pre-relink subscribers still map to their tier.
DEFINE FIELD OVERWRITE stripe_product_ids_previous ON tier TYPE option<array<string>>;
-- `-1` means unlimited; `0` and positive ints are real caps. Limits
-- reset monthly with the billing period (transactions); user_limit
-- is a steady-state cap.
DEFINE FIELD OVERWRITE user_limit              ON tier TYPE int DEFAULT -1;
DEFINE FIELD OVERWRITE transaction_limit       ON tier TYPE int DEFAULT -1;
-- `None` means hard-block at the transaction limit; `Some(n)` means
-- allow over and bill `n` cents per overage transaction via Stripe
-- metered usage.
DEFINE FIELD OVERWRITE overage_fee_cents_per_tx ON tier TYPE option<int>
    ASSERT $value = NONE OR $value >= 0;
DEFINE FIELD OVERWRITE is_active               ON tier TYPE bool DEFAULT true;
DEFINE FIELD OVERWRITE is_archived             ON tier TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE sort_order              ON tier TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE created_at              ON tier TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE updated_at              ON tier TYPE datetime DEFAULT time::now() VALUE time::now();

DEFINE INDEX OVERWRITE idx_tier_slug   ON tier FIELDS slug UNIQUE;
DEFINE INDEX OVERWRITE idx_tier_active ON tier FIELDS is_active, is_archived;

-- ----------------------------------------------------------------------------
-- Forms engine — admin-managed CA/local form library + per-brokerage config.
--
-- Graph-modeled so a transaction's checklist resolves in one traversal:
--   brokerage ->(uses_state, uses_locality)-> form_set
--             -> has_group -> form_group -> has_form -> form
-- minus  brokerage -> hides_form -> form
-- plus   brokerage -> owns_form  -> form   (custom)
--
-- `form_set.scope` is "state" (e.g. California) or "local" (a city /
-- municipality / board). Localities hang off their state via
-- `has_locality`. Groups + forms carry their own sort order so the UI
-- presents them grouped + ordered. `form.applies_*` are the dependency
-- rules (which transaction type / side / special condition includes the
-- form); empty array = applies to all.
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE form_set SCHEMAFULL;
DEFINE FIELD OVERWRITE scope      ON form_set TYPE string ASSERT $value IN ["state", "local"];
DEFINE FIELD OVERWRITE name       ON form_set TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE is_active  ON form_set TYPE bool DEFAULT true;
DEFINE FIELD OVERWRITE created_at ON form_set TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_form_set_scope ON form_set FIELDS scope;

DEFINE TABLE OVERWRITE form_group SCHEMAFULL;
DEFINE FIELD OVERWRITE name       ON form_group TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE sort_order ON form_group TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE created_at ON form_group TYPE datetime DEFAULT time::now();

DEFINE TABLE OVERWRITE form SCHEMAFULL;
DEFINE FIELD OVERWRITE code               ON form TYPE string;
DEFINE FIELD OVERWRITE name               ON form TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE description         ON form TYPE string DEFAULT "";
DEFINE FIELD OVERWRITE includes            ON form TYPE string DEFAULT "";
DEFINE FIELD OVERWRITE form_order          ON form TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE required            ON form TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE allows_multiple     ON form TYPE bool DEFAULT false;
-- Custom (brokerage-owned) forms carry their group inline rather than
-- via a `has_form` edge from a set's group, since they don't belong to
-- a shared form_set. Master/library forms leave these NONE and get
-- their group through the `form_group -> has_form -> form` edge.
DEFINE FIELD OVERWRITE group_name          ON form TYPE option<string>;
DEFINE FIELD OVERWRITE group_order         ON form TYPE option<int>;
-- Dependency rules. The resolver matches with `CONTAINS`, so an empty
-- array means the form NEVER appears on a default checklist (it's
-- still offered in the Add-an-item picker); "applies to everything"
-- is expressed by listing every slug (see `applies_or_all` in the
-- forms controller). The catalog backfill seeds picker-only forms
-- with empty arrays.
DEFINE FIELD OVERWRITE applies_types       ON form TYPE array<string> DEFAULT [];
DEFINE FIELD OVERWRITE applies_sides       ON form TYPE array<string> DEFAULT [];
DEFINE FIELD OVERWRITE applies_conditions  ON form TYPE array<string> DEFAULT [];
DEFINE FIELD OVERWRITE is_active           ON form TYPE bool DEFAULT true;
DEFINE FIELD OVERWRITE created_at          ON form TYPE datetime DEFAULT time::now();

-- Form-engine graph edges.
DEFINE TABLE OVERWRITE has_locality  SCHEMAFULL TYPE RELATION FROM form_set   TO form_set;
DEFINE TABLE OVERWRITE has_group     SCHEMAFULL TYPE RELATION FROM form_set   TO form_group;
DEFINE TABLE OVERWRITE has_form      SCHEMAFULL TYPE RELATION FROM form_group TO form;
DEFINE TABLE OVERWRITE uses_state    SCHEMAFULL TYPE RELATION FROM brokerage  TO form_set;
DEFINE TABLE OVERWRITE uses_locality SCHEMAFULL TYPE RELATION FROM brokerage  TO form_set;
DEFINE TABLE OVERWRITE hides_form    SCHEMAFULL TYPE RELATION FROM brokerage  TO form;
DEFINE TABLE OVERWRITE owns_form     SCHEMAFULL TYPE RELATION FROM brokerage  TO form;

-- Ledger of catalog codes the boot-time backfill has auto-seeded into
-- the master set — one row per code, EVER. A code in this table is
-- never auto-seeded again, so a form an admin deliberately deletes
-- from Admin → Forms stays deleted across deploys, while genuinely new
-- codes added to the compiled library still arrive exactly once.
DEFINE TABLE OVERWRITE seeded_form SCHEMAFULL;
DEFINE FIELD OVERWRITE code       ON seeded_form TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE created_at ON seeded_form TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_seeded_form_code ON seeded_form FIELDS code UNIQUE;

-- Error telemetry: one row per 5xx (and meaningful 4xx) response so
-- super-admins can inspect production failures from /admin/errors
-- without shelling into the host. 404/401/403 are deliberately NOT
-- recorded — vulnerability scanners and expired sessions would flood
-- the table. Rows are pruned after 30 days by the writer.
DEFINE TABLE OVERWRITE error_event SCHEMAFULL;
DEFINE FIELD OVERWRITE status      ON error_event TYPE int;
DEFINE FIELD OVERWRITE method      ON error_event TYPE string;
DEFINE FIELD OVERWRITE path        ON error_event TYPE string;
DEFINE FIELD OVERWRITE detail      ON error_event TYPE string DEFAULT "";
DEFINE FIELD OVERWRITE actor_email ON error_event TYPE option<string>;
DEFINE FIELD OVERWRITE ip          ON error_event TYPE option<string>;
DEFINE FIELD OVERWRITE user_agent  ON error_event TYPE option<string>;
DEFINE FIELD OVERWRITE at          ON error_event TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_error_event_at ON error_event FIELDS at;

-- Seeding bookkeeping (e.g. `engine_criteria_version` — bumped when the
-- compiled checklist engine changes shape and existing DBs must re-sync
-- the engine-owned form criteria).
DEFINE TABLE OVERWRITE seed_meta SCHEMAFULL;
DEFINE FIELD OVERWRITE key        ON seed_meta TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE value      ON seed_meta TYPE int;
DEFINE FIELD OVERWRITE created_at ON seed_meta TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_seed_meta_key ON seed_meta FIELDS key UNIQUE;

DEFINE FIELD OVERWRITE created_at ON brokerage TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE updated_at ON brokerage TYPE datetime DEFAULT time::now() VALUE time::now();

-- ----------------------------------------------------------------------------
-- User
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE user SCHEMAFULL;
-- Lowercased + trimmed at the schema level so equality lookups
-- (login, "is this user already registered?", invite-recipient match)
-- don't have to remember to normalize. The application layer also
-- lowercases for clarity; this is defense in depth.
DEFINE FIELD OVERWRITE email         ON user TYPE string
    VALUE string::lowercase(string::trim($value))
    ASSERT string::is_email($value);
DEFINE FIELD OVERWRITE name          ON user TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE password_hash ON user TYPE string;
-- Object-storage key for the user's avatar PNG. Served from
-- /app/users/{key}/avatar; absent means "no avatar uploaded yet".
DEFINE FIELD OVERWRITE avatar_storage_key ON user TYPE option<string>;
-- Content hash of the current avatar bytes, used as the HTTP ETag.
-- The avatar URL is stable (/app/users/{key}/avatar), so without a
-- validator the browser kept showing a cached copy after the user
-- replaced their photo. Storing the hash lets a conditional request be
-- answered 304 straight from this row, with no object-storage read.
DEFINE FIELD OVERWRITE avatar_etag ON user TYPE option<string>;

-- Email verification — accounts start unverified; the welcome email is only
-- sent AFTER the user clicks the verification link, proving they own the
-- inbox. The verify-token is cleared on success.
-- Session revocation counter. Every issued JWT embeds the value it was
-- minted with; the auth middleware rejects a token whose value is stale.
-- Bumping this invalidates every outstanding session for the user, which
-- is what makes logout and password-change actually revoke access rather
-- than merely clearing one browser's cookie.
DEFINE FIELD OVERWRITE token_version ON user TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE email_verified       ON user TYPE bool DEFAULT false;
-- Password reset. We store a SHA-256 HASH of the emailed token, never
-- the token itself: a database dump (or anyone who can read a row)
-- must not be able to seize accounts. Lookup hashes the presented
-- token and matches on that. Single-use — both fields are cleared the
-- moment a reset succeeds.
DEFINE FIELD OVERWRITE reset_token_hash    ON user TYPE option<string>;
DEFINE FIELD OVERWRITE reset_expires       ON user TYPE option<datetime>;
DEFINE INDEX OVERWRITE idx_user_reset_token ON user FIELDS reset_token_hash;
DEFINE FIELD OVERWRITE verification_token   ON user TYPE option<string>;
DEFINE FIELD OVERWRITE verification_expires ON user TYPE option<datetime>;

-- Forensics: who signed up, from where. Helpful for spotting bulk abuse.
DEFINE FIELD OVERWRITE signup_ip         ON user TYPE option<string>;
DEFINE FIELD OVERWRITE signup_user_agent ON user TYPE option<string>;
DEFINE FIELD OVERWRITE last_login_at     ON user TYPE option<datetime>;

DEFINE FIELD OVERWRITE created_at ON user TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE updated_at ON user TYPE datetime DEFAULT time::now() VALUE time::now();
DEFINE INDEX OVERWRITE idx_user_email             ON user FIELDS email UNIQUE;
DEFINE INDEX OVERWRITE idx_user_verification_token ON user FIELDS verification_token;

DEFINE TABLE OVERWRITE works_at SCHEMAFULL TYPE RELATION FROM user TO brokerage;
DEFINE FIELD OVERWRITE role      ON works_at TYPE string
    ASSERT $value IN ["broker", "agent", "coordinator"];
DEFINE FIELD OVERWRITE joined_at ON works_at TYPE datetime DEFAULT time::now();

-- ----------------------------------------------------------------------------
-- Invitation
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE invitation SCHEMAFULL;
-- Same normalization rule as `user.email` — schema-enforced so a
-- broker pasting `Alice@Example.com` and `alice@example.com` produces
-- one invitation row, not two.
DEFINE FIELD OVERWRITE email      ON invitation TYPE string
    VALUE string::lowercase(string::trim($value))
    ASSERT string::is_email($value);
DEFINE FIELD OVERWRITE role       ON invitation TYPE string
    ASSERT $value IN ["broker", "agent", "coordinator"];
DEFINE FIELD OVERWRITE token      ON invitation TYPE string ASSERT string::len($value) >= 16;
DEFINE FIELD OVERWRITE brokerage  ON invitation TYPE record<brokerage>;
DEFINE FIELD OVERWRITE invited_by ON invitation TYPE record<user>;
DEFINE FIELD OVERWRITE accepted   ON invitation TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE declined   ON invitation TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE created_at ON invitation TYPE datetime DEFAULT time::now();
-- Invitations expire. Without this an invite link granted brokerage
-- access forever — and the invitation email told recipients it expires
-- automatically, which was untrue. Defaulted so rows written before
-- this field existed (and any future writer that forgets it) still get
-- a bounded lifetime rather than an unbounded one.
DEFINE FIELD OVERWRITE expires_at ON invitation TYPE datetime
    DEFAULT time::now() + 14d;
DEFINE INDEX OVERWRITE idx_invitation_token ON invitation FIELDS token UNIQUE;

-- Defense-in-depth against duplicate-pending invitations. The
-- application's `members::invite` handler dedupes against existing
-- pending rows before calling `create_invitation`, but if a future
-- caller bypasses that check (or two requests race past it) this
-- event will reject the second CREATE at the DB layer. Accepted /
-- declined rows stay for history — they only block when *another*
-- row is still pending for the same (brokerage, email).
DEFINE EVENT OVERWRITE invitation_no_duplicate_pending ON invitation
    WHEN $event = "CREATE" THEN {
        LET $dups = (
            SELECT count() FROM invitation
            WHERE brokerage = $after.brokerage
              AND email = $after.email
              AND accepted = false
              AND declined = false
              AND id != $after.id
            GROUP ALL
        );
        IF array::len($dups) > 0 AND $dups[0].count > 0 {
            THROW "duplicate pending invitation for this brokerage + email";
        };
    };

-- ----------------------------------------------------------------------------
-- Transaction (CAR-forms revision)
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE transaction SCHEMAFULL;
DEFINE FIELD OVERWRITE property_address        ON transaction TYPE string
    ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE city                    ON transaction TYPE string DEFAULT "";
DEFINE FIELD OVERWRITE apn                     ON transaction TYPE option<string>;
DEFINE FIELD OVERWRITE postal_code             ON transaction TYPE option<string>;
DEFINE FIELD OVERWRITE price_cents             ON transaction TYPE int DEFAULT 0
    ASSERT $value >= 0;
DEFINE FIELD OVERWRITE client_name             ON transaction TYPE option<string>;
-- Name of the agent who held this transaction before a broker removed
-- them from the team. On removal the `owns` edge is reassigned to the
-- broker (so the deal never falls to "Unassigned"), and the departing
-- agent's name is snapshotted here so the transaction's history shows
-- who originally handled it. `NONE` for transactions that were never
-- orphaned by a removal.
DEFINE FIELD OVERWRITE former_owner_name        ON transaction TYPE option<string>;
DEFINE FIELD OVERWRITE mls_number              ON transaction TYPE option<string>;
DEFINE FIELD OVERWRITE office_file_number      ON transaction TYPE option<string>;
DEFINE FIELD OVERWRITE status                  ON transaction TYPE string DEFAULT "active"
    ASSERT $value IN ["active", "pending", "sold", "canceled", "withdrawn"];
DEFINE FIELD OVERWRITE transaction_type        ON transaction TYPE string DEFAULT "residential"
    ASSERT $value IN [
        "residential", "commercial", "multi_family", "vacant_lots_land",
        "manufactured_home", "business_opportunity",
        "commercial_lease", "rental_lease", "referral"
    ];
DEFINE FIELD OVERWRITE special_sales_condition ON transaction TYPE string DEFAULT "none"
    ASSERT $value IN ["none", "probate", "short_sale", "reo"];
DEFINE FIELD OVERWRITE sales_type              ON transaction TYPE string DEFAULT "listing"
    ASSERT $value IN [
        "listing", "purchase", "listing_and_purchase",
        "lease_tenant", "lease_landlord", "lease_tenant_landlord", "referral"
    ];
DEFINE FIELD OVERWRITE created_at              ON transaction TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE updated_at              ON transaction TYPE datetime DEFAULT time::now() VALUE time::now();

DEFINE TABLE OVERWRITE owns            SCHEMAFULL TYPE RELATION FROM user      TO transaction;
DEFINE TABLE OVERWRITE has_transaction SCHEMAFULL TYPE RELATION FROM brokerage TO transaction;

-- Sort/filter indexes. The transactions list is the hottest read path
-- in the app (every signed-in agent lands here several times a day)
-- and supports sorting by any column. Without these indexes the
-- planner has to scan + sort the whole transaction set per request.
DEFINE INDEX OVERWRITE idx_transaction_created_at        ON transaction FIELDS created_at;
DEFINE INDEX OVERWRITE idx_transaction_status            ON transaction FIELDS status;
DEFINE INDEX OVERWRITE idx_transaction_property_address  ON transaction FIELDS property_address;
DEFINE INDEX OVERWRITE idx_transaction_price_cents       ON transaction FIELDS price_cents;
DEFINE INDEX OVERWRITE idx_transaction_transaction_type  ON transaction FIELDS transaction_type;

-- ----------------------------------------------------------------------------
-- Checklist item (grouped + form-aware)
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE checklist_item SCHEMAFULL;
DEFINE FIELD OVERWRITE title        ON checklist_item TYPE string
    ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE form_code    ON checklist_item TYPE option<string>;
-- Data-driven grouping: the resolved form's group name (e.g.
-- "Mandatory Disclosures", or a locality-labeled "Los Angeles —
-- Mandatory Disclosures") plus its sort order, snapshotted onto the
-- item at creation so the transaction view groups + orders without
-- re-resolving the form library.
DEFINE FIELD OVERWRITE group_name   ON checklist_item TYPE string DEFAULT "Additional Disclosures";
DEFINE FIELD OVERWRITE group_order  ON checklist_item TYPE int DEFAULT 4;
DEFINE FIELD OVERWRITE position        ON checklist_item TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE required        ON checklist_item TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE approval_status ON checklist_item TYPE string DEFAULT "pending"
    ASSERT $value IN ["pending", "approved", "denied"];
DEFINE FIELD OVERWRITE reviewed_at     ON checklist_item TYPE option<datetime>;
DEFINE FIELD OVERWRITE reviewed_by     ON checklist_item TYPE option<record<user>>;
-- Bypass: a broker or compliance officer marks a placeholder as not
-- needed on this file (mandatory forms can be excluded under the right
-- circumstances). A bypassed item counts as complete. Cleared when a
-- document is uploaded against it.
DEFINE FIELD OVERWRITE bypassed_at     ON checklist_item TYPE option<datetime>;
DEFINE FIELD OVERWRITE bypassed_by     ON checklist_item TYPE option<record<user>>;
DEFINE FIELD OVERWRITE created_at      ON checklist_item TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE updated_at      ON checklist_item TYPE datetime DEFAULT time::now() VALUE time::now();

DEFINE TABLE OVERWRITE has_item SCHEMAFULL TYPE RELATION FROM transaction TO checklist_item;

-- ----------------------------------------------------------------------------
-- Document (keyed by CAR form code, attachable to checklist items)
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE document SCHEMAFULL;
DEFINE FIELD OVERWRITE filename     ON document TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE form_code    ON document TYPE string DEFAULT "MISC";
DEFINE FIELD OVERWRITE storage_key  ON document TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE size_bytes   ON document TYPE int DEFAULT 0 ASSERT $value >= 0;
DEFINE FIELD OVERWRITE content_type ON document TYPE string DEFAULT "application/octet-stream";
DEFINE FIELD OVERWRITE signed       ON document TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE version      ON document TYPE int DEFAULT 1 ASSERT $value >= 1;
DEFINE FIELD OVERWRITE created_at   ON document TYPE datetime DEFAULT time::now();

DEFINE TABLE OVERWRITE has_document SCHEMAFULL TYPE RELATION FROM transaction    TO document;
DEFINE TABLE OVERWRITE for_item     SCHEMAFULL TYPE RELATION FROM document       TO checklist_item;
DEFINE TABLE OVERWRITE uploaded     SCHEMAFULL TYPE RELATION FROM user           TO document;
DEFINE TABLE OVERWRITE version_of   SCHEMAFULL TYPE RELATION FROM document       TO document;

-- Server-side ticket for a presigned direct-to-storage upload. Created
-- when the browser asks for an upload URL, consumed by the finalize
-- call that verifies the object (HEAD: exists + within the size cap)
-- and turns it into a `document` row. The row — never the client — is
-- the source of truth for where the object lives and who may finalize
-- it; rows that outlive `expires_at` are swept opportunistically and
-- their objects deleted.
DEFINE TABLE OVERWRITE pending_upload SCHEMAFULL;
DEFINE FIELD OVERWRITE storage_key   ON pending_upload TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE filename      ON pending_upload TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE form_code     ON pending_upload TYPE string DEFAULT "MISC";
DEFINE FIELD OVERWRITE content_type  ON pending_upload TYPE string;
DEFINE FIELD OVERWRITE declared_size ON pending_upload TYPE int ASSERT $value >= 0;
DEFINE FIELD OVERWRITE item_id       ON pending_upload TYPE option<string>;
-- `tx`, not `transaction`: TRANSACTION is a SurrealQL keyword (BEGIN
-- TRANSACTION) and field names shadowing keywords invite parse trouble.
DEFINE FIELD OVERWRITE tx            ON pending_upload TYPE record<transaction>;
DEFINE FIELD OVERWRITE brokerage     ON pending_upload TYPE record<brokerage>;
DEFINE FIELD OVERWRITE user          ON pending_upload TYPE record<user>;
DEFINE FIELD OVERWRITE created_at    ON pending_upload TYPE datetime DEFAULT time::now();
-- This is the finalize-by horizon for orphan cleanup, NOT an upload
-- timeout — the presigned URL's validity only bounds when the PUT may
-- START (signatures are checked at request start), so a legitimate
-- 100 MB transfer on a ~1 Mbit/s uplink can still be in flight two
-- hours later. Six hours comfortably outlasts any real upload while
-- keeping abandoned objects from parking for days. Computed here so
-- the app never writes timestamps for this table.
DEFINE FIELD OVERWRITE expires_at    ON pending_upload TYPE datetime DEFAULT time::now() + 6h;

-- ----------------------------------------------------------------------------
-- Export jobs — queued background builds of the brokerage-wide document
-- archive. One job produces N chunk ZIPs (one per agent + year, split
-- further by month / part when a chunk would exceed the size cap), each
-- uploaded to object storage under `exports/<brokerage>/<job>/` and
-- downloaded via short-lived presigned GETs. Artifacts expire after
-- `expires_at`; the worker's retention sweep purges objects + rows.
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE export_job SCHEMAFULL;
DEFINE FIELD OVERWRITE brokerage    ON export_job TYPE record<brokerage>;
DEFINE FIELD OVERWRITE requested_by ON export_job TYPE record<user>;
DEFINE FIELD OVERWRITE status       ON export_job TYPE string DEFAULT "queued"
    ASSERT $value IN ["queued", "running", "completed", "failed", "canceled"];
-- User-safe failure summary; the full error chain goes to tracing.
DEFINE FIELD OVERWRITE error        ON export_job TYPE option<string>;
-- Compressed bytes actually uploaded so far (sum of finished chunks).
DEFINE FIELD OVERWRITE total_bytes  ON export_job TYPE int DEFAULT 0;
-- Planned chunk count (set once planning finishes) / finished count.
DEFINE FIELD OVERWRITE chunk_total  ON export_job TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE chunks_done  ON export_job TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE created_at   ON export_job TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE started_at   ON export_job TYPE option<datetime>;
DEFINE FIELD OVERWRITE finished_at  ON export_job TYPE option<datetime>;
-- Set when the job reaches a terminal status; the sweep deletes the
-- job (and its objects) once this passes.
DEFINE FIELD OVERWRITE expires_at   ON export_job TYPE option<datetime>;
DEFINE INDEX OVERWRITE idx_export_job_status    ON export_job FIELDS status;
DEFINE INDEX OVERWRITE idx_export_job_brokerage ON export_job FIELDS brokerage;

-- One finished chunk ZIP of an export job. Rows are inserted as each
-- chunk completes so the exports page shows progress; `storage_key`
-- points at the uploaded object.
DEFINE TABLE OVERWRITE export_chunk SCHEMAFULL;
DEFINE FIELD OVERWRITE job           ON export_chunk TYPE record<export_job>;
DEFINE FIELD OVERWRITE seq           ON export_chunk TYPE int;
-- Human label ("Jane Smith — 2025 (part 2)") and the download filename.
DEFINE FIELD OVERWRITE label         ON export_chunk TYPE string;
DEFINE FIELD OVERWRITE filename      ON export_chunk TYPE string;
DEFINE FIELD OVERWRITE storage_key   ON export_chunk TYPE string ASSERT string::len($value) >= 1;
-- Compressed ZIP size (what the user downloads) and the uncompressed
-- content total that went into it.
DEFINE FIELD OVERWRITE size_bytes    ON export_chunk TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE content_bytes ON export_chunk TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE doc_count     ON export_chunk TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE tx_count      ON export_chunk TYPE int DEFAULT 0;
DEFINE FIELD OVERWRITE created_at    ON export_chunk TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_export_chunk_job ON export_chunk FIELDS job;

-- ----------------------------------------------------------------------------
-- Comments — free-text notes attached to either a transaction or a
-- single checklist_item. The polymorphic `target` field carries the
-- record link so a single thread query can hydrate either parent type.
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE comment SCHEMAFULL;
DEFINE FIELD OVERWRITE body       ON comment TYPE string ASSERT string::len($value) >= 1;
DEFINE FIELD OVERWRITE target     ON comment TYPE record
    ASSERT meta::tb($value) IN ["transaction", "checklist_item"];
DEFINE FIELD OVERWRITE author     ON comment TYPE record<user>;
-- Optional pointer to a document this comment refers back to. Set by the
-- system when a new version is uploaded so the prior version stays
-- one click away even after newer ones land at the top of the doc list.
DEFINE FIELD OVERWRITE references_document ON comment TYPE option<record<document>> DEFAULT NONE;
DEFINE FIELD OVERWRITE created_at ON comment TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_comment_target ON comment FIELDS target;

-- ----------------------------------------------------------------------------
-- Audit log — append-only record of security-relevant events. Every signup,
-- login (success/failure), invite, verification, blocked attempt, and admin
-- action lands here for forensic review.
-- ----------------------------------------------------------------------------
DEFINE TABLE OVERWRITE audit_event SCHEMAFULL;
DEFINE FIELD OVERWRITE kind ON audit_event TYPE string
    ASSERT $value IN [
        "signup_pending", "signup_blocked_honeypot", "signup_blocked_pow",
        "signup_blocked_rate_limit", "signup_blocked_blacklist",
        "signup_blocked_duplicate", "verify_success", "verify_failure",
        "login_success", "login_failure", "login_blocked_unverified",
        "logout", "invite_sent", "invite_resent", "invite_cancelled",
        "invite_accepted", "invite_declined", "admin_view",
        "document_deleted",
        "profile_updated", "password_changed", "avatar_updated",
        "password_reset_requested", "password_reset_completed",
        "password_reset_failed",
        "brokerage_deleted", "transaction_deleted",
        "transaction_reassigned",
        "member_removed",
        "tier_created", "tier_updated",
        "brokerage_comp_granted", "brokerage_comp_revoked",
        "error_log_cleared",
        "export_requested", "export_canceled", "export_deleted",
        "export_downloaded",
        "feedback_submitted", "feedback_blocked_honeypot",
        "feedback_blocked_rate_limit",
        "feedback_resolved", "feedback_reopened", "feedback_deleted",
        "maintenance_enabled", "maintenance_disabled",
        "maintenance_notice_set", "maintenance_notice_cleared",
        "passkey_registered", "passkey_removed",
        "storage_orphans_deleted",
        "contact_submitted", "contact_blocked_honeypot",
        "contact_blocked_rate_limit", "contact_blocked_token",
        "user_deleted_by_admin", "brokerage_deleted_by_admin",
        "backup_created", "backup_deleted", "backup_restored",
        "backup_settings_changed",
        "brokerage_updated", "trial_started",
        "brokerage_subscription_synced"
    ];
DEFINE FIELD OVERWRITE actor_email ON audit_event TYPE option<string>;
DEFINE FIELD OVERWRITE actor       ON audit_event TYPE option<record<user>>;
DEFINE FIELD OVERWRITE ip          ON audit_event TYPE option<string>;
DEFINE FIELD OVERWRITE user_agent  ON audit_event TYPE option<string>;
DEFINE FIELD OVERWRITE detail      ON audit_event TYPE option<string>;
DEFINE FIELD OVERWRITE at          ON audit_event TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_audit_at   ON audit_event FIELDS at;
DEFINE INDEX OVERWRITE idx_audit_kind ON audit_event FIELDS kind;
DEFINE INDEX OVERWRITE idx_audit_ip   ON audit_event FIELDS ip;

-- ---------------------------------------------------------------------------
-- Feedback — short notes signed-in users leave via the floating widget.
-- Name/email are denormalized so a note survives its author leaving.
-- ---------------------------------------------------------------------------
DEFINE TABLE OVERWRITE feedback SCHEMAFULL;
-- "feedback" = in-app widget (always signed in); "contact" = public
-- contact form (may be anonymous). Same table so triage is one list.
DEFINE FIELD OVERWRITE kind        ON feedback TYPE string DEFAULT "feedback"
    ASSERT $value IN ["feedback", "contact"];
DEFINE FIELD OVERWRITE user        ON feedback TYPE option<record<user>>;
DEFINE FIELD OVERWRITE user_name   ON feedback TYPE string;
DEFINE FIELD OVERWRITE user_email  ON feedback TYPE string;
DEFINE FIELD OVERWRITE brokerage_name ON feedback TYPE option<string>;
DEFINE FIELD OVERWRITE body        ON feedback TYPE string
    ASSERT string::len($value) >= 1 AND string::len($value) <= 2000;
-- Path the note was sent from (Referer), for "which screen were they on".
DEFINE FIELD OVERWRITE page        ON feedback TYPE option<string>;
DEFINE FIELD OVERWRITE status      ON feedback TYPE string DEFAULT "open"
    ASSERT $value IN ["open", "resolved"];
DEFINE FIELD OVERWRITE resolved_by ON feedback TYPE option<string>;
DEFINE FIELD OVERWRITE resolved_at ON feedback TYPE option<datetime>;
-- Sender IP, recorded for anonymous contacts only — the abuse trail
-- for a form anyone on the internet can reach.
DEFINE FIELD OVERWRITE ip          ON feedback TYPE option<string>;
DEFINE FIELD OVERWRITE created_at  ON feedback TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_feedback_status ON feedback FIELDS status;
DEFINE INDEX OVERWRITE idx_feedback_kind   ON feedback FIELDS kind;
DEFINE INDEX OVERWRITE idx_feedback_at     ON feedback FIELDS created_at;

-- ---------------------------------------------------------------------------
-- System settings — one well-known row (system_setting:main) so operational
-- state survives a restart. Read once at boot into AppState.ops; the admin
-- Ops handlers keep row and cache in step.
-- ---------------------------------------------------------------------------
DEFINE TABLE OVERWRITE system_setting SCHEMAFULL;
DEFINE FIELD OVERWRITE maintenance_mode   ON system_setting TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE maintenance_notice ON system_setting TYPE option<string>;

-- ---------------------------------------------------------------------------
-- Passkeys (WebAuthn credentials). One row per registered authenticator.
-- `credential` is the serialized webauthn-rs Passkey (public key, counter,
-- flags); `cred_id` is its base64url credential id, unique so a sign-in
-- can find the owner with one indexed lookup. `webauthn_id` is the
-- per-user WebAuthn user handle (a UUID minted at first registration and
-- shared by all of that user's passkeys).
-- ---------------------------------------------------------------------------
DEFINE TABLE OVERWRITE passkey SCHEMAFULL;
DEFINE FIELD OVERWRITE user         ON passkey TYPE record<user>;
DEFINE FIELD OVERWRITE webauthn_id  ON passkey TYPE string;
DEFINE FIELD OVERWRITE cred_id      ON passkey TYPE string;
DEFINE FIELD OVERWRITE credential   ON passkey TYPE string;
DEFINE FIELD OVERWRITE label        ON passkey TYPE string DEFAULT "Passkey";
DEFINE FIELD OVERWRITE created_at   ON passkey TYPE datetime DEFAULT time::now();
DEFINE FIELD OVERWRITE last_used_at ON passkey TYPE option<datetime>;
DEFINE INDEX OVERWRITE idx_passkey_user ON passkey FIELDS user;
DEFINE INDEX OVERWRITE idx_passkey_cred ON passkey FIELDS cred_id UNIQUE;

-- ---------------------------------------------------------------------------
-- Backups — one row per stored database export. The bytes live in object
-- storage; this table is the catalog the admin page lists and restores from.
-- ---------------------------------------------------------------------------
DEFINE TABLE OVERWRITE backup SCHEMAFULL;
DEFINE FIELD OVERWRITE storage_key ON backup TYPE string;
DEFINE FIELD OVERWRITE filename    ON backup TYPE string;
DEFINE FIELD OVERWRITE size_bytes  ON backup TYPE int DEFAULT 0;
-- "auto" (scheduler) or "manual" (admin pressed the button).
DEFINE FIELD OVERWRITE kind        ON backup TYPE string DEFAULT "auto"
    ASSERT $value IN ["auto", "manual"];
DEFINE FIELD OVERWRITE created_at  ON backup TYPE datetime DEFAULT time::now();
DEFINE INDEX OVERWRITE idx_backup_at ON backup FIELDS created_at;

-- Backup scheduling lives on the same singleton as the other ops switches.
DEFINE FIELD OVERWRITE backup_enabled        ON system_setting TYPE bool DEFAULT false;
DEFINE FIELD OVERWRITE backup_every_hours    ON system_setting TYPE int DEFAULT 24;
DEFINE FIELD OVERWRITE backup_keep_days      ON system_setting TYPE int DEFAULT 30;
DEFINE FIELD OVERWRITE backup_last_run_at    ON system_setting TYPE option<datetime>;
-- Most recent failed attempt (cleared by the next success), and when the
-- ops list was last emailed about it, so a stuck backup nags daily rather
-- than every ten minutes.
DEFINE FIELD OVERWRITE backup_last_error      ON system_setting TYPE option<string>;
DEFINE FIELD OVERWRITE backup_last_error_at   ON system_setting TYPE option<datetime>;
DEFINE FIELD OVERWRITE backup_alerted_at      ON system_setting TYPE option<datetime>;
