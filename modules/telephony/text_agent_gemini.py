"""The Gemini client for drafts, translation and polishing."""

import http.client
import json
import re
import urllib.error
import urllib.request

from text_agent_config import DRAFT_PREAMBLE, GERMAN_MARKERS, POLISH_MARKERS, TRANSLATE_PREAMBLE, log

# ---------------------------------------------------------------- gemini


class GeminiError(RuntimeError):
    pass


def walk_collect_text(obj):
    found = []

    def visit(node):
        if isinstance(node, dict):
            if node.get("type") == "text" and node.get("text"):
                found.append(node["text"])
            for value in node.values():
                visit(value)
        elif isinstance(node, list):
            for item in node:
                visit(item)

    visit(obj)
    return found


def extract_json_object(text):
    """Best-effort JSON object extraction: models occasionally wrap
    the object in code fences or prose; the first balanced object
    wins, and failure raises GeminiError with the raw excerpt.

    Linear in one pass: brace positions outside strings are collected
    once and matched with a stack, so a flood of unbalanced braces
    (the pathological model-output case) costs a single sweep instead
    of rescanning from every candidate start.
    """
    if not text:
        raise GeminiError("model reply was empty")
    stripped = re.sub(r"```(?:json)?", "", text).strip()
    opens = []
    matches = {}
    in_string = False
    escape = False
    for index, char in enumerate(stripped):
        if in_string:
            if escape:
                escape = False
            elif char == "\\":
                escape = True
            elif char == '"':
                in_string = False
            continue
        if char == '"':
            in_string = True
        elif char == "{":
            opens.append(index)
        elif char == "}" and opens:
            matches[opens.pop()] = index
    for start in sorted(matches):
        try:
            return json.loads(stripped[start : matches[start] + 1])
        except ValueError:
            continue
    raise GeminiError(f"model reply carried no JSON object: {stripped[:200]}")


class GeminiClient:
    def __init__(self, config):
        self.config = config

    def _request(self, payload, timeout=60):
        request = urllib.request.Request(
            f"{self.config.api_base}/interactions",
            data=json.dumps(payload).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "x-goog-api-key": self.config.api_key,
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:500]
            raise GeminiError(f"HTTP {error.code}: {detail}") from error
        except (http.client.HTTPException, urllib.error.URLError, TimeoutError, OSError) as error:
            raise GeminiError(f"request failed: {error}") from error

    def _models(self):
        return [self.config.llm_model, *self.config.llm_fallbacks]

    def _interact(self, preamble, prompt, timeout=60):
        # A high-demand model answers 503 or HANGS (both seen live on
        # gemini-3.8-flash, 2026-10-23). Try the configured standby
        # chain: non-final attempts get the short leash, the last one the
        # full window; the honest last error is what surfaces.
        models = self._models()
        failures = []
        for index, model in enumerate(models):
            last = index == len(models) - 1
            attempt_timeout = timeout if last else min(timeout, max(5, self.config.llm_attempt_timeout))
            payload = {
                "model": model,
                "input": [
                    {
                        "type": "user_input",
                        "content": [{"type": "text", "text": prompt}],
                    }
                ],
                "system_instruction": preamble,
                "store": False,
            }
            try:
                texts = walk_collect_text(self._request(payload, timeout=attempt_timeout))
            except GeminiError as error:
                failures.append(f"{model}: {error}")
                if not last:
                    log(f"model {model} failed ({error}); trying {models[index + 1]}")
                continue
            if not texts:
                failures.append(f"{model}: response carried no text")
                if not last:
                    log(f"model {model} answered no text; trying {models[index + 1]}")
                continue
            return texts[-1].strip()
        raise GeminiError("; ".join(failures) or "no model configured")

    def draft(self, prompt):
        reply = self._interact(f"{DRAFT_PREAMBLE}\n\n{self.config.system_prompt_text()}", prompt)
        parsed = extract_json_object(reply)
        text = str(parsed.get("reply", "")).strip()
        if not text:
            raise GeminiError("draft JSON carried no reply text")
        try:
            confidence = max(0, min(100, round(float(parsed.get("confidence", 0)))))
        except (TypeError, ValueError):
            confidence = 0
        return {
            "text": text,
            "en_gloss": str(parsed.get("en_gloss", "")).strip(),
            "language": str(parsed.get("language", "en")).strip()[:8] or "en",
            "confidence": confidence,
        }

    def translate(self, text, to_language, tone):
        tone_instruction = {
            "shorter": " Make it noticeably shorter.",
            "formal": " Use a more formal register.",
            "casual": " Use a more casual, friendly register.",
        }.get(tone or "", "")
        prompt = (
            f"Translate this SMS draft into {to_language or "the contact's language"}."
            f"{tone_instruction}\n---\n{text}\n---"
        )
        reply = self._interact(TRANSLATE_PREAMBLE, prompt)
        parsed = extract_json_object(reply)
        translated = str(parsed.get("text", "")).strip()
        if not translated:
            raise GeminiError("translate JSON carried no text")
        return translated


def neutralise_turn_markers(text):
    """Break up literal <<< and >>> inside text the model must not be
    able to turn into structure: a contact message carrying a forged
    '<<<OWNER 2>>>' must not open a second turn block."""
    return str(text).replace("<<<", "< < <").replace(">>>", "> > >")


def detect_language_hint(text):
    """Heuristic seed for the prompt (the model makes the call): Polish
    diacritics are decisive, German function words are a strong hint."""
    if not text:
        return None
    if POLISH_MARKERS.search(text):
        return "pl"
    if GERMAN_MARKERS.search(text):
        return "de"
    return None
