import type {
    CampaignAISkill,
    CreateAISkill,
    UpdateAISkill,
} from "@/lib/api/models/app/skills/Skill";
import Request from "../../../Request";

export async function listCampaignSkills(campaignId: string): Promise<{ data: CampaignAISkill[] }> {
    return await Request<{ data: CampaignAISkill[] }>({
        method: "GET",
        url: `/campaigns/${campaignId}/ai/skills`,
        authorization: true,
    });
}

export async function createCampaignSkill(campaignId: string, data: CreateAISkill): Promise<CampaignAISkill> {
    return await Request<CampaignAISkill>({
        method: "POST",
        url: `/campaigns/${campaignId}/ai/skills`,
        data,
        authorization: true,
    });
}

export async function updateCampaignSkill(campaignId: string, skillId: string, data: UpdateAISkill): Promise<CampaignAISkill> {
    return await Request<CampaignAISkill>({
        method: "PATCH",
        url: `/campaigns/${campaignId}/ai/skills/${skillId}`,
        data,
        authorization: true,
    });
}

export async function deleteCampaignSkill(campaignId: string, skillId: string): Promise<{ deleted: boolean }> {
    return await Request<{ deleted: boolean }>({
        method: "DELETE",
        url: `/campaigns/${campaignId}/ai/skills/${skillId}`,
        authorization: true,
    });
}
