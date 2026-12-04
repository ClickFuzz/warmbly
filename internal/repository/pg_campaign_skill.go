package repository

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// CampaignSkillRepository persists per-campaign AI skills.
type CampaignSkillRepository interface {
	Create(ctx context.Context, s *models.CampaignAISkill) (*models.CampaignAISkill, error)
	Update(ctx context.Context, s *models.CampaignAISkill) error
	Delete(ctx context.Context, campaignID, id uuid.UUID) error
	Get(ctx context.Context, campaignID, id uuid.UUID) (*models.CampaignAISkill, error)
	List(ctx context.Context, campaignID uuid.UUID, enabledOnly bool) ([]models.CampaignAISkill, error)
	// GetSkillsMode returns the campaign's skills_mode column.
	GetSkillsMode(ctx context.Context, campaignID uuid.UUID) (models.AISkillsMode, error)
}

type campaignSkillRepository struct {
	DB *db.DB
}

func NewCampaignSkillRepository(database *db.DB) CampaignSkillRepository {
	return &campaignSkillRepository{DB: database}
}

const campaignSkillCols = `id, campaign_id, org_id, name, description, content, enabled, created_at, updated_at`

func scanCampaignSkill(row pgx.Row, s *models.CampaignAISkill) error {
	return row.Scan(&s.ID, &s.CampaignID, &s.OrgID, &s.Name, &s.Description, &s.Content, &s.Enabled, &s.CreatedAt, &s.UpdatedAt)
}

func (r *campaignSkillRepository) Create(ctx context.Context, s *models.CampaignAISkill) (*models.CampaignAISkill, error) {
	out := &models.CampaignAISkill{}
	err := scanCampaignSkill(r.DB.QueryRow(ctx, `
		INSERT INTO campaign_ai_skills (campaign_id, org_id, name, description, content, enabled)
		VALUES ($1, $2, $3, $4, $5, $6)
		RETURNING `+campaignSkillCols,
		s.CampaignID, s.OrgID, s.Name, s.Description, s.Content, s.Enabled), out)
	if err != nil {
		return nil, err
	}
	return out, nil
}

func (r *campaignSkillRepository) Update(ctx context.Context, s *models.CampaignAISkill) error {
	_, err := r.DB.Exec(ctx, `
		UPDATE campaign_ai_skills
		SET name = $3, description = $4, content = $5, enabled = $6, updated_at = now()
		WHERE id = $1 AND campaign_id = $2`,
		s.ID, s.CampaignID, s.Name, s.Description, s.Content, s.Enabled)
	return err
}

func (r *campaignSkillRepository) Delete(ctx context.Context, campaignID, id uuid.UUID) error {
	_, err := r.DB.Exec(ctx, `DELETE FROM campaign_ai_skills WHERE id = $1 AND campaign_id = $2`, id, campaignID)
	return err
}

func (r *campaignSkillRepository) Get(ctx context.Context, campaignID, id uuid.UUID) (*models.CampaignAISkill, error) {
	s := &models.CampaignAISkill{}
	err := scanCampaignSkill(r.DB.QueryRow(ctx,
		`SELECT `+campaignSkillCols+` FROM campaign_ai_skills WHERE id = $1 AND campaign_id = $2`,
		id, campaignID), s)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return s, nil
}

func (r *campaignSkillRepository) List(ctx context.Context, campaignID uuid.UUID, enabledOnly bool) ([]models.CampaignAISkill, error) {
	query := `SELECT ` + campaignSkillCols + ` FROM campaign_ai_skills WHERE campaign_id = $1`
	if enabledOnly {
		query += ` AND enabled = true`
	}
	query += ` ORDER BY created_at DESC`
	rows, err := r.DB.Query(ctx, query, campaignID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]models.CampaignAISkill, 0)
	for rows.Next() {
		var s models.CampaignAISkill
		if err := scanCampaignSkill(rows, &s); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

func (r *campaignSkillRepository) GetSkillsMode(ctx context.Context, campaignID uuid.UUID) (models.AISkillsMode, error) {
	var mode models.AISkillsMode
	err := r.DB.QueryRow(ctx, `SELECT skills_mode FROM campaigns WHERE id = $1`, campaignID).Scan(&mode)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return models.AISkillsModeWorkspace, nil
		}
		return models.AISkillsModeWorkspace, err
	}
	return mode, nil
}
