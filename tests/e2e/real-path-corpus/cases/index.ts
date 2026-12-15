import type { Case } from "../lib/case";
import { acpCases } from "./acp";
import { askCases } from "./ask";
import { inputCases } from "./input";
import { renderCases } from "./render";
import { sessionCases } from "./session";

export const cases: Case[] = [...renderCases, ...acpCases, ...askCases, ...inputCases, ...sessionCases];
