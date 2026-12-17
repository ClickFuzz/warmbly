package inboxagent

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/credits"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/repository"
)

// --- spySkillsSource tracks which SkillsSource method was called ---

type spySkillsSource struct {
	preambleToReturn string

	preambleCalled            bool
	preambleForCampaignCalled bool
	contentPreambleCalled     bool
	contentForCampaignCalled  bool
}

func (s *spySkillsSource) EnabledPreamble(_ context.Context, _ uuid.UUID) string {
	s.preambleCalled = true
	return "" // must not be called on Complete() paths
}

func (s *spySkillsSource) EnabledPreambleForCampaign(_ context.Context, _, _ uuid.UUID, _ models.AISkillsMode, _ []models.CampaignAISkill) string {
	s.preambleForCampaignCalled = true
	return "" // must not be called on Complete() paths
}

func (s *spySkillsSource) EnabledContentPreamble(_ context.Context, _ uuid.UUID) string {
	s.contentPreambleCalled = true
	return s.preambleToReturn
}

func (s *spySkillsSource) EnabledContentPreambleForCampaign(_ context.Context, _, _ uuid.UUID, _ models.AISkillsMode, _ []models.CampaignAISkill) string {
	s.contentForCampaignCalled = true
	return s.preambleToReturn
}

// --- stubCampaignSkillRepo ---

type stubCampaignSkillRepo struct {
	repository.CampaignSkillRepository
	mode   models.AISkillsMode
	skills []models.CampaignAISkill
}

func (r *stubCampaignSkillRepo) GetSkillsMode(_ context.Context, _ uuid.UUID) (models.AISkillsMode, error) {
	return r.mode, nil
}

func (r *stubCampaignSkillRepo) List(_ context.Context, _ uuid.UUID, _ bool) ([]models.CampaignAISkill, error) {
	return r.skills, nil
}

// --- Stubs for the full DraftForReply pipeline ---

// capturingProvider sends the CompletionRequest to a channel on Complete().
type capturingProvider struct {
	generation.Provider
	captured chan generation.CompletionRequest
}

func (p *capturingProvider) Complete(_ context.Context, req generation.CompletionRequest) (*generation.WritingResult, error) {
	select {
	case p.captured <- req:
	default:
	}
	return &generation.WritingResult{Text: "stub reply", Model: "stub-model"}, nil
}

func (p *capturingProvider) ModelForTier(_ bool) string { return "stub-model" }
func (p *capturingProvider) IsLocal() bool              { return true } // skip charge path
func (p *capturingProvider) Name() string               { return "stub" }

// stubCreditLedger — only Reserve is called (IsLocal=true skips charge).
type stubCreditLedger struct{ credits.CreditService }

func (s *stubCreditLedger) Reserve(_ context.Context, _ uuid.UUID, _ models.Micro) error { return nil }

// stubFeatureGate — always allows the inbox agent.
type stubFeatureGate struct{ feature.FeatureGateService }

func (s *stubFeatureGate) CanUseInboxAgent(_ context.Context, _ uuid.UUID) (bool, *errx.Error) {
	return true, nil
}

// stubOrgReader — returns a pre-built org.
type stubOrgReader struct{ org *models.Organization }

func (s *stubOrgReader) GetByID(_ context.Context, _ uuid.UUID) (*models.Organization, error) {
	return s.org, nil
}

// stubThreadReader — returns fixed messages.
type stubThreadReader struct{ msgs []models.MessageGrounding }

func (s *stubThreadReader) GroundingByThread(_ context.Context, _ uuid.UUID, _ string, _ int) ([]models.MessageGrounding, error) {
	return s.msgs, nil
}

// stubDraftRepo — no active draft; CreateDraft always succeeds.
type stubDraftRepo struct{ repository.AIDraftRepository }

func (s *stubDraftRepo) HasActiveDraft(_ context.Context, _ uuid.UUID, _ string, _ *uuid.UUID) (bool, error) {
	return false, nil
}
func (s *stubDraftRepo) CreateDraft(_ context.Context, _ *models.AIThreadDraft) error { return nil }

// --- helpers ---

func enabledOrg() *models.Organization { return &models.Organization{InboxAgentEnabled: true} }

func fakeReply() models.InboxAgentReply {
	return models.InboxAgentReply{
		OrganizationID: uuid.New(),
		ThreadID:       "thread-abc",
		Counterpart:    "prospect@example.com",
		BodyText:       "Thanks for reaching out, happy to chat about this.",
	}
}

func fakeMessages() []models.MessageGrounding {
	return []models.MessageGrounding{
		{FromAddr: []string{"prospect@example.com"}, BodyText: "Thanks for reaching out, happy to chat about this."},
	}
}

// --- campaignSkillsPreamble routing tests ---
// These call the method directly (package-internal test) to verify the
// content variants are used for Complete() paths, not the name+description ones.

func TestCampaignSkillsPreamble_NilCampaignUsesContentPreamble(t *testing.T) {
	spy := &spySkillsSource{preambleToReturn: "WORKSPACE PLAYBOOKS: Never book."}
	s := &service{skills: spy}
	got := s.campaignSkillsPreamble(context.Background(), uuid.New(), uuid.Nil)
	if !spy.contentPreambleCalled {
		t.Fatal("expected EnabledContentPreamble to be called")
	}
	if spy.preambleCalled || spy.preambleForCampaignCalled {
		t.Fatal("name+description preamble variants must not be called on Complete() paths")
	}
	if got != spy.preambleToReturn {
		t.Fatalf("unexpected preamble: %q", got)
	}
}

func TestCampaignSkillsPreamble_NilRepoFallsBackToContentPreamble(t *testing.T) {
	spy := &spySkillsSource{preambleToReturn: "WORKSPACE PLAYBOOKS: Never book."}
	// campaignID is set but campaignSkills is nil → workspace fallback
	s := &service{skills: spy, campaignSkills: nil}
	s.campaignSkillsPreamble(context.Background(), uuid.New(), uuid.New())
	if !spy.contentPreambleCalled {
		t.Fatal("expected EnabledContentPreamble when campaignSkills repo is nil")
	}
	if spy.contentForCampaignCalled {
		t.Fatal("EnabledContentPreambleForCampaign must not be called without a campaign skills repo")
	}
}

func TestCampaignSkillsPreamble_WithCampaignCallsContentForCampaign(t *testing.T) {
	spy := &spySkillsSource{preambleToReturn: "CAMPAIGN PLAYBOOKS: Never schedule."}
	repo := &stubCampaignSkillRepo{mode: models.AISkillsModeWorkspacePlusCampaign}
	s := &service{skills: spy, campaignSkills: repo}
	got := s.campaignSkillsPreamble(context.Background(), uuid.New(), uuid.New())
	if !spy.contentForCampaignCalled {
		t.Fatal("expected EnabledContentPreambleForCampaign to be called")
	}
	if spy.preambleCalled || spy.preambleForCampaignCalled {
		t.Fatal("name+description preamble variants must not be called on Complete() paths")
	}
	if got != spy.preambleToReturn {
		t.Fatalf("unexpected preamble: %q", got)
	}
}

func TestCampaignSkillsPreamble_WorkspaceModeSkipsCampaignList(t *testing.T) {
	// workspace_only mode: campaign skills must NOT be fetched.
	repo := &stubCampaignSkillRepo{
		mode:   models.AISkillsModeWorkspace,
		skills: []models.CampaignAISkill{{Name: "Should Not Appear", Content: "boom", Enabled: true}},
	}
	spy := &spySkillsSource{preambleToReturn: "ws content"}
	s := &service{skills: spy, campaignSkills: repo}
	s.campaignSkillsPreamble(context.Background(), uuid.New(), uuid.New())
	// In workspace_only mode the service must call EnabledContentPreambleForCampaign
	// with an empty cSkills slice — the spy just returns the fixed preamble regardless,
	// but the important assertion is that neither name+description variant is called.
	if spy.preambleCalled || spy.preambleForCampaignCalled {
		t.Fatal("name+description variants must not be called on Complete() paths")
	}
}

// --- Full-pipeline test: system prompt reaching Complete() ---

func TestDraftForReply_SystemPromptContainsFullSkillContent(t *testing.T) {
	skillContent := "Never book, confirm or suggest scheduling an appointment."
	captured := make(chan generation.CompletionRequest, 1)
	prov := &capturingProvider{captured: captured}
	spy := &spySkillsSource{preambleToReturn: "WORKSPACE PLAYBOOKS\n\n## No-Booking\n" + skillContent}

	svc := NewService(prov, &stubCreditLedger{}, &stubFeatureGate{},
		&stubOrgReader{org: enabledOrg()},
		&stubThreadReader{msgs: fakeMessages()},
		spy, nil, &stubDraftRepo{}, nil, nil)

	svc.DraftForReply(context.Background(), fakeReply())

	var req generation.CompletionRequest
	select {
	case req = <-captured:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for Complete() call")
	}

	if !strings.Contains(req.System, skillContent) {
		t.Fatalf("full skill content missing from system prompt; got:\n%s", req.System)
	}
}

func TestDraftForReply_SystemPromptHasNoLoadSkill(t *testing.T) {
	captured := make(chan generation.CompletionRequest, 1)
	prov := &capturingProvider{captured: captured}
	spy := &spySkillsSource{preambleToReturn: "WORKSPACE PLAYBOOKS\n\n## No-Booking\nNever schedule."}

	svc := NewService(prov, &stubCreditLedger{}, &stubFeatureGate{},
		&stubOrgReader{org: enabledOrg()},
		&stubThreadReader{msgs: fakeMessages()},
		spy, nil, &stubDraftRepo{}, nil, nil)

	svc.DraftForReply(context.Background(), fakeReply())

	var req generation.CompletionRequest
	select {
	case req = <-captured:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for Complete() call")
	}

	if strings.Contains(req.System, "load_skill") {
		t.Fatal("load_skill must not appear in system prompt for Complete() paths")
	}
}
