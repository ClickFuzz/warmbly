package skills

import (
	"context"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// stubSkillRepo satisfies repository.SkillRepository for unit tests without a DB.
type stubSkillRepo struct {
	skills []models.AISkill
}

func (r *stubSkillRepo) List(_ context.Context, _ uuid.UUID, enabledOnly bool) ([]models.AISkill, error) {
	if !enabledOnly {
		return r.skills, nil
	}
	var out []models.AISkill
	for _, sk := range r.skills {
		if sk.Enabled {
			out = append(out, sk)
		}
	}
	return out, nil
}

func (r *stubSkillRepo) Get(_ context.Context, _, id uuid.UUID) (*models.AISkill, error) {
	for i := range r.skills {
		if r.skills[i].ID == id {
			return &r.skills[i], nil
		}
	}
	return nil, nil
}

func (r *stubSkillRepo) GetByName(_ context.Context, _ uuid.UUID, name string) (*models.AISkill, error) {
	for i := range r.skills {
		if strings.EqualFold(r.skills[i].Name, name) {
			return &r.skills[i], nil
		}
	}
	return nil, nil
}

func (r *stubSkillRepo) Create(_ context.Context, sk *models.AISkill) (*models.AISkill, error) {
	r.skills = append(r.skills, *sk)
	return sk, nil
}

func (r *stubSkillRepo) Update(_ context.Context, sk *models.AISkill) error {
	for i := range r.skills {
		if r.skills[i].ID == sk.ID {
			r.skills[i] = *sk
			return nil
		}
	}
	return nil
}

func (r *stubSkillRepo) Delete(_ context.Context, _, _ uuid.UUID) error { return nil }

// helpers

func svc(skills ...models.AISkill) Service {
	return NewService(&stubSkillRepo{skills: skills})
}

func wsSkill(name, content string, enabled bool) models.AISkill {
	return models.AISkill{ID: uuid.New(), Name: name, Content: content, Enabled: enabled}
}

func campSkill(name, content string, enabled bool) models.CampaignAISkill {
	return models.CampaignAISkill{ID: uuid.New(), CampaignID: uuid.New(), Name: name, Content: content, Enabled: enabled}
}

// --- EnabledContentPreamble ---

func TestEnabledContentPreamble_EmptyWhenNoSkills(t *testing.T) {
	s := svc()
	got := s.EnabledContentPreamble(context.Background(), uuid.New())
	if got != "" {
		t.Fatalf("expected empty preamble with no skills, got %q", got)
	}
}

func TestEnabledContentPreamble_ExcludesDisabledSkills(t *testing.T) {
	s := svc(
		wsSkill("Active", "Do this.", true),
		wsSkill("Inactive", "Do not do this.", false),
	)
	got := s.EnabledContentPreamble(context.Background(), uuid.New())
	if strings.Contains(got, "Do not do this") {
		t.Fatal("disabled skill content appeared in preamble")
	}
	if !strings.Contains(got, "Do this.") {
		t.Fatal("enabled skill content missing from preamble")
	}
}

func TestEnabledContentPreamble_ContainsFullContent(t *testing.T) {
	content := "Never book, confirm or suggest scheduling an appointment."
	s := svc(wsSkill("No-Booking", content, true))
	got := s.EnabledContentPreamble(context.Background(), uuid.New())
	if !strings.Contains(got, content) {
		t.Fatalf("full skill content not in preamble; got: %q", got)
	}
}

func TestEnabledContentPreamble_NoLoadSkillInstruction(t *testing.T) {
	s := svc(wsSkill("My Playbook", "Some instructions.", true))
	got := s.EnabledContentPreamble(context.Background(), uuid.New())
	if strings.Contains(got, "load_skill") {
		t.Fatal("load_skill instruction must not appear in content preamble")
	}
}

func TestEnabledContentPreamble_FallsBackToDescription(t *testing.T) {
	sk := wsSkill("Fallback", "", true)
	sk.Description = "Use plain language."
	s := svc(sk)
	got := s.EnabledContentPreamble(context.Background(), uuid.New())
	if !strings.Contains(got, "Use plain language.") {
		t.Fatal("description fallback not used when content is empty")
	}
}

// --- EnabledContentPreambleForCampaign: campaign_only mode ---

func TestContentPreambleForCampaign_CampaignOnlyMode(t *testing.T) {
	wsContent := "Workspace instruction"
	campContent := "Campaign-specific: never schedule appointments."
	s := svc(wsSkill("Workspace Skill", wsContent, true))
	cSkills := []models.CampaignAISkill{campSkill("Campaign Skill", campContent, true)}

	got := s.EnabledContentPreambleForCampaign(context.Background(), uuid.New(), uuid.New(),
		models.AISkillsModeCampaign, cSkills)

	if strings.Contains(got, wsContent) {
		t.Fatal("workspace skill leaked into campaign_only preamble")
	}
	if !strings.Contains(got, campContent) {
		t.Fatal("campaign skill content missing from campaign_only preamble")
	}
}

// --- EnabledContentPreambleForCampaign: workspace_only mode ---

func TestContentPreambleForCampaign_WorkspaceOnlyMode(t *testing.T) {
	wsContent := "Workspace instruction"
	campContent := "Should not appear"
	s := svc(wsSkill("Workspace Skill", wsContent, true))
	cSkills := []models.CampaignAISkill{campSkill("Campaign Skill", campContent, true)}

	got := s.EnabledContentPreambleForCampaign(context.Background(), uuid.New(), uuid.New(),
		models.AISkillsModeWorkspace, cSkills)

	if strings.Contains(got, campContent) {
		t.Fatal("campaign skill leaked into workspace_only preamble")
	}
	if !strings.Contains(got, wsContent) {
		t.Fatal("workspace skill content missing from workspace_only preamble")
	}
}

// --- EnabledContentPreambleForCampaign: workspace_plus_campaign mode ---

func TestContentPreambleForCampaign_MergedMode_BothPresent(t *testing.T) {
	wsContent := "Workspace general instruction"
	campContent := "Campaign override: do not schedule."
	s := svc(wsSkill("General", wsContent, true))
	cSkills := []models.CampaignAISkill{campSkill("Booking", campContent, true)}

	got := s.EnabledContentPreambleForCampaign(context.Background(), uuid.New(), uuid.New(),
		models.AISkillsModeWorkspacePlusCampaign, cSkills)

	if !strings.Contains(got, wsContent) {
		t.Fatal("workspace skill missing from merged preamble")
	}
	if !strings.Contains(got, campContent) {
		t.Fatal("campaign skill missing from merged preamble")
	}
}

func TestContentPreambleForCampaign_MergedMode_CampaignOverridesWorkspace(t *testing.T) {
	s := svc(wsSkill("Booking Policy", "Workspace version: schedule freely.", true))
	cSkills := []models.CampaignAISkill{
		campSkill("Booking Policy", "Campaign version: never schedule.", true),
	}

	got := s.EnabledContentPreambleForCampaign(context.Background(), uuid.New(), uuid.New(),
		models.AISkillsModeWorkspacePlusCampaign, cSkills)

	if strings.Contains(got, "schedule freely") {
		t.Fatal("workspace skill should be overridden by same-named campaign skill")
	}
	if !strings.Contains(got, "never schedule") {
		t.Fatal("campaign override skill content missing")
	}
}

func TestContentPreambleForCampaign_MergedMode_DisabledCampaignSkillExcluded(t *testing.T) {
	s := svc(wsSkill("General", "Workspace instruction", true))
	cSkills := []models.CampaignAISkill{
		campSkill("Secret", "Should not appear", false), // disabled
	}

	got := s.EnabledContentPreambleForCampaign(context.Background(), uuid.New(), uuid.New(),
		models.AISkillsModeWorkspacePlusCampaign, cSkills)

	if strings.Contains(got, "Should not appear") {
		t.Fatal("disabled campaign skill appeared in preamble")
	}
}

// --- name+description preamble (RunAgent paths) still uses load_skill ---

func TestEnabledPreamble_StillContainsLoadSkillHint(t *testing.T) {
	s := svc(wsSkill("My Playbook", "Full content here.", true))
	got := s.EnabledPreamble(context.Background(), uuid.New())
	if !strings.Contains(got, "load_skill") {
		t.Fatal("RunAgent preamble should still reference load_skill")
	}
	if strings.Contains(got, "Full content here.") {
		t.Fatal("RunAgent preamble must not embed full content; it uses load_skill instead")
	}
}
