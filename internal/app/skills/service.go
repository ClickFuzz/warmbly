// Package skills manages org AI skills (playbooks): CRUD for the settings UI,
// plus the two hooks the AI features use — an enabled-skills preamble injected
// into every agent/research/reply prompt, and a name lookup backing the
// load_skill tool.
package skills

import (
	"context"
	"fmt"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type Service interface {
	List(ctx context.Context, orgID uuid.UUID) ([]models.AISkill, *errx.Error)
	Get(ctx context.Context, orgID, id uuid.UUID) (*models.AISkill, *errx.Error)
	Create(ctx context.Context, orgID uuid.UUID, req *models.CreateAISkill) (*models.AISkill, *errx.Error)
	Update(ctx context.Context, orgID, id uuid.UUID, req *models.UpdateAISkill) (*models.AISkill, *errx.Error)
	Delete(ctx context.Context, orgID, id uuid.UUID) *errx.Error

	// EnabledPreamble renders the enabled skills' name + description for a
	// system prompt (empty when the org has none). The model calls load_skill
	// to read a skill's full content when relevant. Use only in RunAgent paths
	// where the load_skill tool is available.
	EnabledPreamble(ctx context.Context, orgID uuid.UUID) string
	// EnabledPreambleForCampaign renders the name+description preamble applying
	// the campaign's skills_mode. Use only in RunAgent paths.
	EnabledPreambleForCampaign(ctx context.Context, orgID, campaignID uuid.UUID, mode models.AISkillsMode, campaignSkills []models.CampaignAISkill) string

	// EnabledContentPreamble renders the enabled skills' full content inline
	// for tool-less Complete() paths where load_skill is unavailable.
	EnabledContentPreamble(ctx context.Context, orgID uuid.UUID) string
	// EnabledContentPreambleForCampaign renders the full-content preamble
	// applying the campaign's skills_mode. Use in Complete() paths.
	EnabledContentPreambleForCampaign(ctx context.Context, orgID, campaignID uuid.UUID, mode models.AISkillsMode, campaignSkills []models.CampaignAISkill) string

	// GetByName backs the load_skill tool; returns nil when not found or disabled.
	GetByName(ctx context.Context, orgID uuid.UUID, name string) (*models.AISkill, error)
}

type service struct {
	repo repository.SkillRepository
}

func NewService(repo repository.SkillRepository) Service {
	return &service{repo: repo}
}

func (s *service) List(ctx context.Context, orgID uuid.UUID) ([]models.AISkill, *errx.Error) {
	out, err := s.repo.List(ctx, orgID, false)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to list skills")
	}
	return out, nil
}

func (s *service) Get(ctx context.Context, orgID, id uuid.UUID) (*models.AISkill, *errx.Error) {
	sk, err := s.repo.Get(ctx, orgID, id)
	if err != nil {
		return nil, errx.New(errx.Internal, "failed to read skill")
	}
	if sk == nil {
		return nil, errx.ErrNotFound
	}
	return sk, nil
}

func (s *service) Create(ctx context.Context, orgID uuid.UUID, req *models.CreateAISkill) (*models.AISkill, *errx.Error) {
	name := strings.TrimSpace(req.Name)
	if name == "" {
		return nil, errx.New(errx.BadRequest, "name is required")
	}
	if len(req.Content) > models.MaxSkillContentBytes {
		return nil, errx.New(errx.BadRequest, "skill content is too long (max 32KB)")
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	sk := &models.AISkill{
		OrgID: orgID, Name: name, Description: strings.TrimSpace(req.Description),
		Content: req.Content, Enabled: enabled,
	}
	out, err := s.repo.Create(ctx, sk)
	if err != nil {
		return nil, errx.New(errx.Conflict, "a skill with that name already exists")
	}
	return out, nil
}

func (s *service) Update(ctx context.Context, orgID, id uuid.UUID, req *models.UpdateAISkill) (*models.AISkill, *errx.Error) {
	sk, xerr := s.Get(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if req.Name != nil {
		n := strings.TrimSpace(*req.Name)
		if n == "" {
			return nil, errx.New(errx.BadRequest, "name is required")
		}
		sk.Name = n
	}
	if req.Description != nil {
		sk.Description = strings.TrimSpace(*req.Description)
	}
	if req.Content != nil {
		if len(*req.Content) > models.MaxSkillContentBytes {
			return nil, errx.New(errx.BadRequest, "skill content is too long (max 32KB)")
		}
		sk.Content = *req.Content
	}
	if req.Enabled != nil {
		sk.Enabled = *req.Enabled
	}
	if err := s.repo.Update(ctx, sk); err != nil {
		return nil, errx.New(errx.Conflict, "a skill with that name already exists")
	}
	return sk, nil
}

func (s *service) Delete(ctx context.Context, orgID, id uuid.UUID) *errx.Error {
	if err := s.repo.Delete(ctx, orgID, id); err != nil {
		return errx.New(errx.Internal, "failed to delete skill")
	}
	return nil
}

func (s *service) EnabledPreamble(ctx context.Context, orgID uuid.UUID) string {
	skills, err := s.repo.List(ctx, orgID, true)
	if err != nil || len(skills) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("YOUR WORKSPACE PLAYBOOKS. These are how this team wants things done. Call load_skill(\"<name>\") to read the full playbook when one is relevant to the task:")
	for _, sk := range skills {
		desc := sk.Description
		if desc == "" {
			desc = "(no description)"
		}
		fmt.Fprintf(&b, "\n- %s: %s", sk.Name, desc)
	}
	return b.String()
}

func (s *service) EnabledPreambleForCampaign(ctx context.Context, orgID, _ uuid.UUID, mode models.AISkillsMode, campaignSkills []models.CampaignAISkill) string {
	switch mode {
	case models.AISkillsModeCampaign:
		return renderCampaignPreamble(campaignSkills)
	case models.AISkillsModeWorkspacePlusCampaign:
		ws, err := s.repo.List(ctx, orgID, true)
		if err != nil {
			ws = nil
		}
		return renderMergedPreamble(ws, campaignSkills)
	default: // workspace_only
		return s.EnabledPreamble(ctx, orgID)
	}
}

func (s *service) EnabledContentPreamble(ctx context.Context, orgID uuid.UUID) string {
	skills, err := s.repo.List(ctx, orgID, true)
	if err != nil || len(skills) == 0 {
		return ""
	}
	return renderWorkspaceContentPreamble(skills)
}

func (s *service) EnabledContentPreambleForCampaign(ctx context.Context, orgID, _ uuid.UUID, mode models.AISkillsMode, campaignSkills []models.CampaignAISkill) string {
	switch mode {
	case models.AISkillsModeCampaign:
		return renderCampaignContentPreamble(campaignSkills)
	case models.AISkillsModeWorkspacePlusCampaign:
		ws, err := s.repo.List(ctx, orgID, true)
		if err != nil {
			ws = nil
		}
		return renderMergedContentPreamble(ws, campaignSkills)
	default: // workspace_only
		return s.EnabledContentPreamble(ctx, orgID)
	}
}

// renderCampaignPreamble is the preamble for campaign-only skills.
func renderCampaignPreamble(skills []models.CampaignAISkill) string {
	enabled := make([]models.CampaignAISkill, 0, len(skills))
	for _, sk := range skills {
		if sk.Enabled {
			enabled = append(enabled, sk)
		}
	}
	if len(enabled) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("YOUR CAMPAIGN PLAYBOOKS. These are specific instructions for this campaign. Call load_skill(\"<name>\") to read the full playbook when one is relevant:")
	for _, sk := range enabled {
		desc := sk.Description
		if desc == "" {
			desc = "(no description)"
		}
		fmt.Fprintf(&b, "\n- %s: %s", sk.Name, desc)
	}
	return b.String()
}

// renderMergedPreamble merges workspace and campaign skills; campaign skills
// take precedence over workspace skills with the same name (case-insensitive).
func renderMergedPreamble(workspace []models.AISkill, campaign []models.CampaignAISkill) string {
	// Build a set of overridden names from campaign skills.
	overridden := make(map[string]bool, len(campaign))
	for _, sk := range campaign {
		if sk.Enabled {
			overridden[strings.ToLower(sk.Name)] = true
		}
	}
	var rows []string
	for _, sk := range workspace {
		if sk.Enabled && !overridden[strings.ToLower(sk.Name)] {
			desc := sk.Description
			if desc == "" {
				desc = "(no description)"
			}
			rows = append(rows, fmt.Sprintf("- %s: %s", sk.Name, desc))
		}
	}
	for _, sk := range campaign {
		if sk.Enabled {
			desc := sk.Description
			if desc == "" {
				desc = "(no description)"
			}
			rows = append(rows, fmt.Sprintf("- %s: %s [campaign]", sk.Name, desc))
		}
	}
	if len(rows) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("YOUR WORKSPACE + CAMPAIGN PLAYBOOKS. These are how this team wants things done. Campaign playbooks take precedence. Call load_skill(\"<name>\") to read the full playbook when relevant:")
	for _, r := range rows {
		b.WriteString("\n")
		b.WriteString(r)
	}
	return b.String()
}

// skillBody returns the best available instruction text for a skill: its full
// content when set, or its description as a fallback.
func skillBody(content, description string) string {
	if c := strings.TrimSpace(content); c != "" {
		return c
	}
	return strings.TrimSpace(description)
}

// renderWorkspaceContentPreamble builds the full-content workspace preamble for
// tool-less completions. Each enabled skill's body is embedded inline.
func renderWorkspaceContentPreamble(skills []models.AISkill) string {
	type row struct{ name, body string }
	var rows []row
	for _, sk := range skills {
		if !sk.Enabled {
			continue
		}
		if b := skillBody(sk.Content, sk.Description); b != "" {
			rows = append(rows, row{sk.Name, b})
		}
	}
	if len(rows) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("WORKSPACE PLAYBOOKS — follow these precisely; they override all generic guidance in this prompt where they conflict:")
	for _, r := range rows {
		fmt.Fprintf(&b, "\n\n## %s\n%s", r.name, r.body)
	}
	return b.String()
}

// renderCampaignContentPreamble builds the full-content campaign-only preamble.
func renderCampaignContentPreamble(skills []models.CampaignAISkill) string {
	type row struct{ name, body string }
	var rows []row
	for _, sk := range skills {
		if !sk.Enabled {
			continue
		}
		if b := skillBody(sk.Content, sk.Description); b != "" {
			rows = append(rows, row{sk.Name, b})
		}
	}
	if len(rows) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("CAMPAIGN PLAYBOOKS — follow these precisely; they override all generic guidance in this prompt where they conflict:")
	for _, r := range rows {
		fmt.Fprintf(&b, "\n\n## %s\n%s", r.name, r.body)
	}
	return b.String()
}

// renderMergedContentPreamble builds the full-content merged preamble; campaign
// skills take precedence over workspace skills with the same name.
func renderMergedContentPreamble(workspace []models.AISkill, campaign []models.CampaignAISkill) string {
	overridden := make(map[string]bool, len(campaign))
	for _, sk := range campaign {
		if sk.Enabled {
			overridden[strings.ToLower(sk.Name)] = true
		}
	}
	type row struct{ name, body, tag string }
	var rows []row
	for _, sk := range workspace {
		if !sk.Enabled || overridden[strings.ToLower(sk.Name)] {
			continue
		}
		if b := skillBody(sk.Content, sk.Description); b != "" {
			rows = append(rows, row{sk.Name, b, ""})
		}
	}
	for _, sk := range campaign {
		if !sk.Enabled {
			continue
		}
		if b := skillBody(sk.Content, sk.Description); b != "" {
			rows = append(rows, row{sk.Name, b, " [campaign]"})
		}
	}
	if len(rows) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("WORKSPACE + CAMPAIGN PLAYBOOKS — follow these precisely; campaign playbooks take precedence and both override all generic guidance in this prompt where they conflict:")
	for _, r := range rows {
		fmt.Fprintf(&b, "\n\n## %s%s\n%s", r.name, r.tag, r.body)
	}
	return b.String()
}

func (s *service) GetByName(ctx context.Context, orgID uuid.UUID, name string) (*models.AISkill, error) {
	sk, err := s.repo.GetByName(ctx, orgID, name)
	if err != nil {
		return nil, err
	}
	if sk == nil || !sk.Enabled {
		return nil, nil
	}
	return sk, nil
}
