-- Remove retroactive delivery_failure holds written by the up migration.
-- Note: holds created by IngestDeliverabilityEvent after the up migration ran
-- are also removed here, leaving those contacts unpaused until the up migration
-- is re-applied or they receive a new bounce event.
UPDATE campaign_leads
SET paused_at    = NULL,
    paused_until = NULL,
    pause_reason = NULL,
    pause_source = NULL
WHERE pause_source = 'delivery_failure';

-- Restore the CHECK constraint without 'delivery_failure'.
ALTER TABLE public.campaign_leads DROP CONSTRAINT IF EXISTS campaign_leads_pause_source_check;

ALTER TABLE public.campaign_leads
    ADD CONSTRAINT campaign_leads_pause_source_check
    CHECK (pause_source IS NULL OR pause_source IN (
        'manual', 'out_of_office', 'inbox_tagging', 'cc', 'crm', 'review'
    )) NOT VALID;
