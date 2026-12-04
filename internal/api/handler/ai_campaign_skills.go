// Campaign-scoped AI skills CRUD. Callers need manage_campaigns to read and
// manage_settings to write, matching the access control on other campaign
// settings endpoints. Every mutation audits with the ai_skill entity so the
// spine refreshes teammates.
package handler

import (
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
)

// ListCampaignSkills — GET /campaigns/:id/ai/skills
func (h *Handler) ListCampaignSkills(c *gin.Context) {
	campaignID, cerr := h.ownedCampaign(c)
	if cerr != nil {
		errx.JSON(c, cerr)
		return
	}
	if h.CampaignSkillRepo == nil {
		c.JSON(http.StatusOK, gin.H{"data": []any{}})
		return
	}
	list, err := h.CampaignSkillRepo.List(c.Request.Context(), campaignID, false)
	if err != nil {
		errx.JSON(c, errx.New(errx.Internal, "failed to list campaign skills"))
		return
	}
	c.JSON(http.StatusOK, gin.H{"data": list})
}

// CreateCampaignSkill — POST /campaigns/:id/ai/skills
func (h *Handler) CreateCampaignSkill(c *gin.Context) {
	campaignID, cerr := h.ownedCampaign(c)
	if cerr != nil {
		errx.JSON(c, cerr)
		return
	}
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil || h.CampaignSkillRepo == nil {
		errx.JSON(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	var req models.CreateAISkill
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.JSON(c, errx.InvalidBody(err))
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		errx.JSON(c, errx.New(errx.BadRequest, "name is required"))
		return
	}
	if len(req.Content) > models.MaxSkillContentBytes {
		errx.JSON(c, errx.New(errx.BadRequest, "skill content is too long (max 32KB)"))
		return
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	sk := &models.CampaignAISkill{
		CampaignID:  campaignID,
		OrgID:       *orgID,
		Name:        name,
		Description: strings.TrimSpace(req.Description),
		Content:     req.Content,
		Enabled:     enabled,
	}
	out, err := h.CampaignSkillRepo.Create(c.Request.Context(), sk)
	if err != nil {
		errx.JSON(c, errx.New(errx.Conflict, "a skill with that name already exists in this campaign"))
		return
	}
	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityAISkill, &out.ID, nil, map[string]string{"name": out.Name, "campaign_id": campaignID.String()})
	c.JSON(http.StatusOK, out)
}

// UpdateCampaignSkill — PATCH /campaigns/:id/ai/skills/:skillId
func (h *Handler) UpdateCampaignSkill(c *gin.Context) {
	campaignID, cerr := h.ownedCampaign(c)
	if cerr != nil {
		errx.JSON(c, cerr)
		return
	}
	if h.CampaignSkillRepo == nil {
		errx.JSON(c, errx.ErrNotFound)
		return
	}
	skillID, err := uuid.Parse(c.Param("skillId"))
	if err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, "invalid skill id"))
		return
	}
	var req models.UpdateAISkill
	if err := c.ShouldBindJSON(&req); err != nil {
		errx.JSON(c, errx.InvalidBody(err))
		return
	}
	sk, err := h.CampaignSkillRepo.Get(c.Request.Context(), campaignID, skillID)
	if err != nil || sk == nil {
		errx.JSON(c, errx.ErrNotFound)
		return
	}
	if req.Name != nil {
		n := strings.TrimSpace(*req.Name)
		if n == "" {
			errx.JSON(c, errx.New(errx.BadRequest, "name is required"))
			return
		}
		sk.Name = n
	}
	if req.Description != nil {
		sk.Description = strings.TrimSpace(*req.Description)
	}
	if req.Content != nil {
		if len(*req.Content) > models.MaxSkillContentBytes {
			errx.JSON(c, errx.New(errx.BadRequest, "skill content is too long (max 32KB)"))
			return
		}
		sk.Content = *req.Content
	}
	if req.Enabled != nil {
		sk.Enabled = *req.Enabled
	}
	if uerr := h.CampaignSkillRepo.Update(c.Request.Context(), sk); uerr != nil {
		errx.JSON(c, errx.New(errx.Conflict, "a skill with that name already exists in this campaign"))
		return
	}
	h.auditOrg(c, models.AuditActionUpdate, models.AuditEntityAISkill, &sk.ID, nil, map[string]string{"name": sk.Name, "campaign_id": campaignID.String()})
	c.JSON(http.StatusOK, sk)
}

// DeleteCampaignSkill — DELETE /campaigns/:id/ai/skills/:skillId
func (h *Handler) DeleteCampaignSkill(c *gin.Context) {
	campaignID, cerr := h.ownedCampaign(c)
	if cerr != nil {
		errx.JSON(c, cerr)
		return
	}
	if h.CampaignSkillRepo == nil {
		errx.JSON(c, errx.ErrNotFound)
		return
	}
	skillID, err := uuid.Parse(c.Param("skillId"))
	if err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, "invalid skill id"))
		return
	}
	if derr := h.CampaignSkillRepo.Delete(c.Request.Context(), campaignID, skillID); derr != nil {
		errx.JSON(c, errx.New(errx.Internal, "failed to delete campaign skill"))
		return
	}
	h.auditOrg(c, models.AuditActionDelete, models.AuditEntityAISkill, &skillID, nil, map[string]string{"campaign_id": campaignID.String()})
	c.JSON(http.StatusOK, gin.H{"deleted": true})
}
