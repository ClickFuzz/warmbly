import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import {
    listCampaignSkills,
    createCampaignSkill,
    updateCampaignSkill,
    deleteCampaignSkill,
} from "@/lib/api/client/app/campaigns/skills/campaignSkills";
import type {
    CreateAISkill,
    UpdateAISkill,
} from "@/lib/api/models/app/skills/Skill";

const key = (campaignId: string) => ["campaigns", campaignId, "ai", "skills"];

export function useCampaignSkills(campaignId: string) {
    return useQuery({
        queryKey: key(campaignId),
        queryFn: () => listCampaignSkills(campaignId),
        staleTime: 30_000,
    });
}

export function useCreateCampaignSkill(campaignId: string) {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (data: CreateAISkill) => createCampaignSkill(campaignId, data),
        onSuccess: () => qc.invalidateQueries({ queryKey: key(campaignId) }),
    });
}

export function useUpdateCampaignSkill(campaignId: string) {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (input: { id: string; data: UpdateAISkill }) =>
            updateCampaignSkill(campaignId, input.id, input.data),
        onSuccess: () => qc.invalidateQueries({ queryKey: key(campaignId) }),
    });
}

export function useDeleteCampaignSkill(campaignId: string) {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (skillId: string) => deleteCampaignSkill(campaignId, skillId),
        onSuccess: () => qc.invalidateQueries({ queryKey: key(campaignId) }),
    });
}
