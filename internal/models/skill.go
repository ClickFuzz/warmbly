package models

import (
	"time"

	"github.com/google/uuid"
)

// MaxSkillContentBytes caps a skill's markdown body.
const MaxSkillContentBytes = 32 * 1024

// AISkillsMode controls which skill set the inbox agent loads for a campaign.
type AISkillsMode string

const (
	// AISkillsModeWorkspace uses only the workspace's enabled skills (default).
	AISkillsModeWorkspace AISkillsMode = "workspace_only"
	// AISkillsModeWorkspacePlusCampaign merges workspace and campaign skills;
	// campaign instructions take precedence when both name the same skill.
	AISkillsModeWorkspacePlusCampaign AISkillsMode = "workspace_plus_campaign"
	// AISkillsModeCampaign uses only the campaign's enabled skills; zero skills
	// are applied when the campaign has none.
	AISkillsModeCampaign AISkillsMode = "campaign_only"
)

// AISkill is an org-authored playbook the AI features can load and follow.
type AISkill struct {
	ID          uuid.UUID `json:"id"`
	OrgID       uuid.UUID `json:"org_id"`
	Name        string    `json:"name"`
	Description string    `json:"description"`
	Content     string    `json:"content"`
	Enabled     bool      `json:"enabled"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// CreateAISkill is the write payload for a new skill.
type CreateAISkill struct {
	Name        string `json:"name" binding:"required"`
	Description string `json:"description"`
	Content     string `json:"content"`
	Enabled     *bool  `json:"enabled"`
}

// UpdateAISkill patches a skill; nil fields are left unchanged.
type UpdateAISkill struct {
	Name        *string `json:"name"`
	Description *string `json:"description"`
	Content     *string `json:"content"`
	Enabled     *bool   `json:"enabled"`
}

// CampaignAISkill is a campaign-scoped playbook, stored separately from
// org-level skills so editing one campaign's skill never touches another.
type CampaignAISkill struct {
	ID          uuid.UUID `json:"id"`
	CampaignID  uuid.UUID `json:"campaign_id"`
	OrgID       uuid.UUID `json:"org_id"`
	Name        string    `json:"name"`
	Description string    `json:"description"`
	Content     string    `json:"content"`
	Enabled     bool      `json:"enabled"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// UpdateCampaignSkillsMode is the write payload for PATCH
// /campaigns/:id/ai/skills-mode.
type UpdateCampaignSkillsMode struct {
	Mode AISkillsMode `json:"mode" binding:"required"`
}
