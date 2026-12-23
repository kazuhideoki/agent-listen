# Listening Observations

Write notes as a reusable primary-evidence index—detailed enough that a future reader or text-only model with a different question can make an independent judgment or see exactly what remains unresolved, rather than a narrow summary tailored only to today's prompt.

## Language and Searchability

- Write in the primary spoken language of the conversation.
- Preserve decisive phrasing, numbers, negations, conditions, proper nouns, and mixed-language technical terms in their original wording so future `agent-listen notes` searches can match them reliably.

## Structure and Metadata

Use a `# YYYY-MM-DD Topic` heading followed directly by metadata bullets and chronological entries—do not replace detailed entries with an executive summary:

- **Archive & source scope**: `snapshot_id` (if archived), `archived_range`, `sources`, `coverage` (`complete` or `incomplete`), `gaps`, and `silence_skipped` (when non-empty). Never use a temporary cache clip path as a permanent reference.
- **Verification scope**: `listened_ranges` (only intervals where audio actually arrived and was heard—a saved archive can span much more than what was heard; tag overview speed such as `(1.25x)` when not `1x`), `route` (`direct` or `delegated`), `model` (if known), and `listened_at`.

## Chronological Entries

- Anchor every topic shift, proposal, question, objection, correction, or decision with `HH:MM:SS` (or a short sub-minute span) in the recording's time zone—never collapse several minutes into a single bullet.
- Record the question raised, options considered, reasoning, constraints, numbers, exceptions, disagreements, later corrections, and open questions—including heard details outside today's immediate prompt.

## Evidence Discipline

- **Facts vs. impressions**: Record audible cues (interruptions, pauses, laughter, hesitation, overlapping speech, emphatic or uncertain tone) alongside what was said, and explicitly qualify listener impressions (e.g., "sounds hesitant", "冗談交じりに聞こえる"). Never invent unstated motives or treat brief acknowledgments as confirmed agreement.
- **Uncertainty & gaps**: Mark unclear speaker attribution, overlapping voices, competing hearings, and differences from local ASR drafts (especially flipped negations or misheard names). Separate any unverified draft context from heard audio, and never interpret recording `gaps` as conversational silence.
- **Re-listening & boundaries**: When listening again, append newly heard details at the relevant timestamp and update `listened_ranges`. If two hearings disagree, retain both readings and explain the ambiguity. Keep external code analysis, implementation proposals, and unnecessary personal data out of the note.
