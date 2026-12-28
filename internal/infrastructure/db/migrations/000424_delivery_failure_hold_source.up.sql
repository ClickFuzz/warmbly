-- Extend the campaign_leads.pause_source CHECK constraint to allow
-- 'delivery_failure', the source written by IngestDeliverabilityEvent for
-- every bounce so that addressFine bounces (transient, full mailbox, reputation
-- block) also stop future follow-ups, not only the hard-invalid ones handled by
-- RecordEmailBounced.

ALTER TABLE public.campaign_leads DROP CONSTRAINT IF EXISTS campaign_leads_pause_source_check;

ALTER TABLE public.campaign_leads
    ADD CONSTRAINT campaign_leads_pause_source_check
    CHECK (pause_source IS NULL OR pause_source IN (
        'manual', 'out_of_office', 'inbox_tagging', 'cc', 'crm', 'review', 'delivery_failure'
    )) NOT VALID;

-- Retroactive hold: apply indefinite delivery_failure holds to contacts that
-- already have bounce events and are still active leads in non-completed
-- campaigns. The guard mirrors automaticHoldGuard: we write only when the lead
-- is currently unheld, or when the existing active hold is a dated OOO /
-- inbox_tagging hold (delivery failure takes precedence).
UPDATE campaign_leads cl
SET paused_at    = CASE
                       WHEN cl.paused_at IS NOT NULL
                            AND (cl.paused_until IS NULL OR cl.paused_until > NOW())
                       THEN cl.paused_at
                       ELSE NOW()
                   END,
    paused_until = NULL,
    pause_reason = 'Email delivery failed: prior bounce event',
    pause_source = 'delivery_failure'
FROM campaigns c
WHERE cl.campaign_id = c.id
  AND c.status <> 'completed'
  AND cl.contact_id IN (
      SELECT DISTINCT contact_id
      FROM deliverability_events
      WHERE event_type = 'bounce'
        AND contact_id IS NOT NULL
  )
  AND (
      -- No active hold: safe to write
      NOT (cl.paused_at IS NOT NULL AND (cl.paused_until IS NULL OR cl.paused_until > NOW()))
      -- Dated OOO/inbox_tagging hold: delivery failure supersedes it
      OR (cl.pause_source IN ('out_of_office', 'inbox_tagging') AND cl.paused_until IS NOT NULL)
  );

-- Retroactive suppression: add suppressed_recipients rows for email addresses
-- confirmed as invalid (bounce_cause = 'recipient_invalid' in event metadata).
-- These should have been suppressed unconditionally but were only suppressed when
-- AutoSuppressOnBounce was enabled. Unknown-cause bounces (CauseUnknown) are
-- deliberately excluded: they set bounced_at but their address validity is
-- unconfirmed. Use the earliest matching event per address; skip existing rows.
INSERT INTO suppressed_recipients (organization_id, email, reason, source, campaign_id)
SELECT DISTINCT ON (de.organization_id, de.recipient_email)
    de.organization_id,
    de.recipient_email,
    'bounce: prior confirmed invalid address',
    'bounce',
    de.campaign_id
FROM deliverability_events de
WHERE de.event_type = 'bounce'
  AND de.contact_id IS NOT NULL
  AND de.metadata->>'bounce_cause' = 'recipient_invalid'
ORDER BY de.organization_id, de.recipient_email, de.created_at ASC
ON CONFLICT (organization_id, email) DO NOTHING;
