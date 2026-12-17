export interface SkillInfo {
  skillId: string;
  name: string;
  description: string;
  version: string;
  enabled?: boolean;
  source?: string;
  builtin?: boolean;
  requiredToolIds?: string[];
  missingToolIds?: string[] | null;
}
export interface SkillLibrarySettings {
  roots: string[];
  disabledSkillIds: string[];
  automatic: boolean;
  skills: SkillInfo[];
  catalogError?: string | null;
  unavailableRoots?: string[];
}
export function mentionedSkillIds(input: string): string[] {
  return [...new Set([...input.matchAll(/(?<![\w$\\])\$([a-zA-Z_][\w.:-]*)/g)].map((match) => match[1].replace(/[.:]+$/, '')))];
}
export function skillSelectionForInput(input: string) {
  return {required: mentionedSkillIds(input).map((skillId) => ({skillId})), autoSelect: true};
}

export function removeSkillMention(input: string, skillId: string): string {
  return input.replace(/(?<![\w$\\])\$([a-zA-Z_][\w.:-]*)/g, (whole, id: string) => {
    const normalized = id.replace(/[.:]+$/, '');
    return normalized === skillId ? whole.slice(normalized.length + 1) : whole;
  }).trimStart();
}
