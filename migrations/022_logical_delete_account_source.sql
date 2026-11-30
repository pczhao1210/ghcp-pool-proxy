-- Retired rows keep their identity as the target of provider_attempts and other history foreign keys.
-- Nullable columns without defaults are metadata-only changes and do not rewrite the tables.
ALTER TABLE accounts ADD COLUMN deleted_at timestamptz;
ALTER TABLE backend_pools ADD COLUMN deleted_at timestamptz;
ALTER TABLE client_profiles ADD COLUMN deleted_at timestamptz;

-- NOT VALID enforces the constraint on new writes immediately without failing the upgrade on legacy rows.
ALTER TABLE accounts
    ADD CONSTRAINT accounts_account_source_check
    CHECK (account_source IN ('personal', 'org_business_seat', 'enterprise_seat')) NOT VALID;

DO $validate_account_source$
BEGIN
    IF EXISTS (
        SELECT 1 FROM accounts
        WHERE account_source NOT IN ('personal', 'org_business_seat', 'enterprise_seat')
    ) THEN
        RAISE NOTICE 'accounts_account_source_check left NOT VALID: accounts with an unknown account_source exist; repair them with the operations runbook, then run ALTER TABLE accounts VALIDATE CONSTRAINT accounts_account_source_check';
    ELSE
        ALTER TABLE accounts VALIDATE CONSTRAINT accounts_account_source_check;
    END IF;
END
$validate_account_source$;
