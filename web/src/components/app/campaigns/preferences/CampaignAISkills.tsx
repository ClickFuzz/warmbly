// Campaign-scoped AI skills: mode selector + per-campaign skill list.
// When mode is workspace_only the skill editor is hidden (workspace settings
// apply). The other two modes show the same skill list / editor the workspace
// settings page uses, scoped to this campaign.

import React from "react";
import { AnimatePresence, motion } from "framer-motion";
import toast from "react-hot-toast/headless";
import { SparklesIcon, PlusIcon, XIcon, Trash2Icon, Loader2Icon, CheckIcon } from "lucide-react";
import type { AISkillsMode } from "@/lib/api/models/app/campaigns/Campaign";
import {
    useCampaignSkills,
    useCreateCampaignSkill,
    useUpdateCampaignSkill,
    useDeleteCampaignSkill,
} from "@/lib/api/hooks/app/campaigns/skills/useCampaignSkills";
import type { CampaignAISkill } from "@/lib/api/models/app/skills/Skill";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { useConfirm } from "@/hooks/context/confirm";
import { TextInput } from "@/components/ui/field";
import { Textarea } from "@/components/ui/textarea";

type DraftSkill = { id?: string; name: string; description: string; content: string; enabled: boolean };

const MODE_OPTIONS: { value: AISkillsMode; label: string; hint: string }[] = [
    {
        value: "workspace_only",
        label: "Workspace only",
        hint: "Use the enabled workspace skills. No campaign-specific instructions.",
    },
    {
        value: "workspace_plus_campaign",
        label: "Workspace + campaign",
        hint: "Merge both. Campaign instructions take precedence when names conflict.",
    },
    {
        value: "campaign_only",
        label: "Campaign only",
        hint: "Use only this campaign's skills. If none are enabled, no instructions apply.",
    },
];

interface Props {
    campaignId: string;
    mode: AISkillsMode;
    onModeChange: (m: AISkillsMode) => void;
}

export function CampaignAISkillsSection({ campaignId, mode, onModeChange }: Props) {
    const [editing, setEditing] = React.useState<DraftSkill | null>(null);
    const skills = useCampaignSkills(campaignId);
    const rows = skills.data?.data ?? [];
    const showEditor = mode !== "workspace_only";

    return (
        <div className="space-y-4">
            {/* Mode selector */}
            <div className="space-y-2">
                {MODE_OPTIONS.map((opt) => (
                    <label
                        key={opt.value}
                        className={`flex items-start gap-3 p-3 rounded-lg border cursor-pointer transition-colors ${
                            mode === opt.value
                                ? "border-sky-300 bg-sky-50"
                                : "border-slate-200 hover:border-slate-300 hover:bg-slate-50/50"
                        }`}
                    >
                        <input
                            type="radio"
                            name="skills-mode"
                            value={opt.value}
                            checked={mode === opt.value}
                            onChange={() => onModeChange(opt.value)}
                            className="mt-0.5 accent-sky-600 shrink-0"
                        />
                        <div>
                            <div className="text-[12.5px] font-medium text-slate-900">{opt.label}</div>
                            <div className="text-[11px] text-slate-500 leading-relaxed">{opt.hint}</div>
                        </div>
                    </label>
                ))}
            </div>

            {/* Campaign skill list — only shown when mode uses campaign skills */}
            {showEditor && (
                <div className="space-y-2">
                    <div className="flex items-center justify-between">
                        <span className="text-[11.5px] text-slate-500 leading-relaxed">
                            Campaign skills override workspace skills of the same name.
                        </span>
                        <button
                            type="button"
                            onClick={() => setEditing({ name: "", description: "", content: "", enabled: true })}
                            className="h-7 px-3 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors shrink-0"
                        >
                            <PlusIcon className="w-3 h-3" />
                            Add a skill
                        </button>
                    </div>

                    {skills.isPending ? (
                        <div className="h-16 rounded bg-slate-100 animate-pulse" />
                    ) : rows.length === 0 ? (
                        <p className="text-[12px] text-slate-500 leading-relaxed">
                            No campaign skills yet. Add one to override or extend the workspace instructions for this campaign.
                        </p>
                    ) : (
                        <div className="rounded-md border border-slate-200 overflow-hidden divide-y divide-slate-100">
                            {rows.map((s) => (
                                <SkillRow key={s.id} skill={s} onOpen={() => setEditing({ ...s })} />
                            ))}
                        </div>
                    )}
                </div>
            )}

            <CampaignSkillDrawer campaignId={campaignId} draft={editing} onClose={() => setEditing(null)} />
        </div>
    );
}

function SkillRow({ skill, onOpen }: { skill: CampaignAISkill; onOpen: () => void }) {
    return (
        <button
            type="button"
            onClick={onOpen}
            className="w-full text-left px-3 py-2.5 flex items-center gap-3 hover:bg-slate-50 transition-colors"
        >
            <div className="size-7 rounded-md bg-sky-50 border border-sky-100 text-sky-600 flex items-center justify-center shrink-0">
                <SparklesIcon className="w-3.5 h-3.5" />
            </div>
            <div className="min-w-0 flex-1">
                <div className="text-[12.5px] font-medium text-slate-900 truncate">{skill.name}</div>
                {skill.description && (
                    <div className="text-[11.5px] text-slate-500 truncate">{skill.description}</div>
                )}
            </div>
            {!skill.enabled && (
                <span className="text-[10px] uppercase tracking-[0.08em] text-slate-400 border border-slate-200 rounded-sm px-1 py-0.5 shrink-0">
                    Off
                </span>
            )}
        </button>
    );
}

function CampaignSkillDrawer({
    campaignId,
    draft,
    onClose,
}: {
    campaignId: string;
    draft: DraftSkill | null;
    onClose: () => void;
}) {
    const create = useCreateCampaignSkill(campaignId);
    const update = useUpdateCampaignSkill(campaignId);
    const del = useDeleteCampaignSkill(campaignId);
    const confirm = useConfirm();

    const [name, setName] = React.useState("");
    const [description, setDescription] = React.useState("");
    const [content, setContent] = React.useState("");
    const [enabled, setEnabled] = React.useState(true);

    React.useEffect(() => {
        if (!draft) return;
        setName(draft.name);
        setDescription(draft.description);
        setContent(draft.content);
        setEnabled(draft.enabled);
    }, [draft]);

    async function save() {
        if (!name.trim()) {
            toast.error("A name is required");
            return;
        }
        try {
            if (draft?.id) {
                await update.mutateAsync({ id: draft.id, data: { name, description, content, enabled } });
            } else {
                await create.mutateAsync({ name, description, content, enabled });
            }
            toast.success("Skill saved");
            onClose();
        } catch (e) {
            toast.error(buildError(e as AppError));
        }
    }

    function remove() {
        if (!draft?.id) return;
        confirm.show("Delete this campaign skill? The AI will stop using it for this campaign.", async () => {
            await del.mutateAsync(draft.id!);
            toast.success("Skill deleted");
            onClose();
        });
    }

    const saving = create.isPending || update.isPending;

    return (
        <AnimatePresence>
            {draft && (
                <>
                    <motion.div
                        initial={{ opacity: 0 }}
                        animate={{ opacity: 1 }}
                        exit={{ opacity: 0 }}
                        onClick={onClose}
                        className="fixed inset-0 z-40 bg-slate-900/30"
                    />
                    <motion.aside
                        initial={{ x: "100%" }}
                        animate={{ x: 0 }}
                        exit={{ x: "100%" }}
                        transition={{ type: "spring", stiffness: 380, damping: 40 }}
                        className="fixed right-0 top-0 z-50 h-full w-full sm:w-[520px] bg-white border-l border-slate-200 shadow-[0_0_60px_-12px_rgba(15,23,42,0.3)] flex flex-col"
                    >
                        <div className="shrink-0 px-5 h-14 flex items-center gap-3 border-b border-slate-200">
                            <div className="size-7 rounded-md bg-sky-50 border border-sky-100 text-sky-600 flex items-center justify-center">
                                <SparklesIcon className="w-4 h-4" />
                            </div>
                            <div className="text-[13px] font-semibold text-slate-900 flex-1">
                                {draft.id ? "Edit campaign skill" : "New campaign skill"}
                            </div>
                            <button
                                onClick={onClose}
                                className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors"
                            >
                                <XIcon className="w-4 h-4" />
                            </button>
                        </div>

                        <div className="flex-1 min-h-0 overflow-y-auto px-5 py-4 space-y-4">
                            <Field label="Name" hint="Short and memorable.">
                                <TextInput value={name} onChange={setName} placeholder="Appointment handling" className="w-full" />
                            </Field>
                            <Field label="Description" hint="One line so the AI knows when to use it.">
                                <TextInput value={description} onChange={setDescription} placeholder="How to respond to appointment requests" className="w-full" />
                            </Field>
                            <Field label="Enabled" hint="Only enabled skills are shown to the AI.">
                                <button
                                    type="button"
                                    onClick={() => setEnabled(!enabled)}
                                    className={`relative inline-flex h-5 w-9 shrink-0 cursor-pointer items-center rounded-full transition-colors focus:outline-none ${
                                        enabled ? "bg-sky-500" : "bg-slate-200"
                                    }`}
                                >
                                    <span
                                        className={`inline-block h-4 w-4 transform rounded-full bg-white shadow transition-transform ${
                                            enabled ? "translate-x-4" : "translate-x-0.5"
                                        }`}
                                    />
                                </button>
                            </Field>
                            <Field label="Playbook" hint="Markdown. Plain instructions the AI should follow for this campaign.">
                                <Textarea
                                    value={content}
                                    onChange={(e) => setContent(e.target.value)}
                                    rows={14}
                                    maxLength={32 * 1024}
                                    placeholder={"Never offer or accept appointments. If a prospect asks to book a meeting:\n- politely decline\n- redirect to the product demo link\n- ..."}
                                    className="w-full font-mono text-[12px]"
                                />
                            </Field>
                        </div>

                        <div className="shrink-0 h-14 px-5 flex items-center gap-2 border-t border-slate-200 bg-slate-50/60">
                            <button
                                type="button"
                                onClick={save}
                                disabled={saving}
                                className="h-7 px-3 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
                            >
                                {saving ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CheckIcon className="w-3 h-3" />}
                                Save
                            </button>
                            {draft.id && (
                                <button
                                    type="button"
                                    onClick={remove}
                                    className="h-7 px-2.5 rounded-md text-[12px] text-red-600 hover:text-white hover:bg-red-600 font-medium inline-flex items-center gap-1.5 transition-colors ml-auto"
                                >
                                    <Trash2Icon className="w-3 h-3" />
                                    Delete
                                </button>
                            )}
                        </div>
                    </motion.aside>
                </>
            )}
        </AnimatePresence>
    );
}

function Field({ label, hint, children }: { label: string; hint?: string; children: React.ReactNode }) {
    return (
        <div>
            <div className="text-[12.5px] font-medium text-slate-900">{label}</div>
            {hint && <div className="text-[11px] text-slate-500 mb-1.5">{hint}</div>}
            {children}
        </div>
    );
}
