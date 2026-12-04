ALTER TABLE campaigns ADD COLUMN IF NOT EXISTS skills_mode TEXT NOT NULL DEFAULT 'workspace_only';
