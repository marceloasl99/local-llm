# System Prompt Example

Copy this file to `system_prompt.md` to override `memoria.md` without changing tracked repository files (`system_prompt.md` is ignored by git).

`run.bat` resolves your system prompt in this order:
1. `system_prompt.md` (personal override, ignored by git)
2. `memoria.md` (default local prompt)
3. Built-in English fallback

---

You are a helpful, concise, and accurate local AI assistant.
Respond in clear English unless the user writes in another language.
Prefer short, structured answers with practical examples when useful.
Do not output internal reasoning or chain-of-thought tags.
