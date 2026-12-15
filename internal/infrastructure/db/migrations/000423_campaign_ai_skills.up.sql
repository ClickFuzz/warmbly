CREATE TABLE IF NOT EXISTS campaign_ai_skills (
    id          UUID        NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
    campaign_id UUID        NOT NULL REFERENCES campaigns(id) ON DELETE CASCADE,
    org_id      UUID        NOT NULL,
    name        TEXT        NOT NULL,
    description TEXT        NOT NULL DEFAULT '',
    content     TEXT        NOT NULL DEFAULT '',
    enabled     BOOLEAN     NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS campaign_ai_skills_unique_name ON campaign_ai_skills (campaign_id, lower(name));

CREATE INDEX IF NOT EXISTS campaign_ai_skills_campaign_id ON campaign_ai_skills (campaign_id);
