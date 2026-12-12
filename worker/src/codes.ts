// Join codes, and which games may open rooms.

/** No 0/O or 1/I: a code is read off a screen and typed by hand. */
export const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
export const CODE_LENGTH = 6;
const GAME_ID = /^[a-z0-9][a-z0-9-]{0,31}$/;
/** Codes are random; on the rare clash with a room in use, a host just gets another. */
export const CODE_TRIES = 5;

export function newCode(): string {
	const bytes = crypto.getRandomValues(new Uint8Array(CODE_LENGTH));
	// 32 letters: the low 5 bits of a random byte pick one evenly.
	return Array.from(bytes, (b) => CODE_ALPHABET[b & 31]).join("");
}

/** A code as typed: any case, with spaces, dashes or dots between the letters. "" when it can't be a code. */
export function normalizeCode(typed: string): string {
	const code = decodeURIComponent(typed).toUpperCase().replace(/[\s.\-·]/g, "");
	const valid = code.length === CODE_LENGTH && [...code].every((c) => CODE_ALPHABET.includes(c));
	return valid ? code : "";
}

export function gameAllowed(env: { GAMES?: string }, game: string): boolean {
	if (!GAME_ID.test(game)) {
		return false;
	}
	const games = (env.GAMES ?? "").split(",").map((g) => g.trim());
	return games.includes("*") || games.includes(game);
}
