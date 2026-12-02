"""The Gemini Interactions-API client."""

import base64
import http.client
import json
import urllib.error
import urllib.request

from voice_agent_audio import ensure_wav
from voice_agent_config import SYSTEM_PREAMBLE

# ---------------------------------------------------------------- gemini


def walk_collect(obj, wanted_type):
    """Collect payload fields of one item type from any response shape.

    The documented CreateInteraction response nests model output under
    steps[].content[] with type-tagged blocks, but the walker deliberately
    ignores the envelope: model shapes drift, and a shape-tolerant reader
    turns that drift into a logged warning instead of a failed call.
    """
    found = []

    def visit(node):
        if isinstance(node, dict):
            node_type = node.get("type") or node.get("mimeType") or node.get("mime_type")
            if node_type == wanted_type:
                data = node.get("text") or node.get("data")
                if data:
                    found.append((data, node.get("mime_type") or node.get("mimeType")))
            inline = node.get("inlineData") or node.get("inline_data")
            if isinstance(inline, dict) and inline.get("data"):
                found.append((inline["data"], inline.get("mimeType") or inline.get("mime_type")))
            for value in node.values():
                visit(value)
        elif isinstance(node, list):
            for item in node:
                visit(item)

    visit(obj)
    return found


class GeminiError(RuntimeError):
    pass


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
                raw = response.read().decode("utf-8")
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:500]
            raise GeminiError(f"HTTP {error.code}: {detail}") from error
        except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException) as error:
            raise GeminiError(f"request failed: {error}") from error
        try:
            return json.loads(raw)
        except ValueError as error:
            # A provider hiccup (HTML error page, truncated body) must be
            # a GeminiError, not a bare ValueError: the call loop and the
            # greeting render recover from GeminiError, a ValueError
            # becomes a boot crash loop or a silent reload death.
            raise GeminiError(f"non-JSON response: {raw[:200]}") from error

    def _audio_content(self, wav_bytes):
        return {
            "type": "audio",
            "mime_type": "audio/wav",
            "data": base64.b64encode(wav_bytes).decode("ascii"),
            "sample_rate": 8000,
            "channels": 1,
        }

    def transcribe(self, wav_bytes):
        payload = {
            "model": self.config.llm_model,
            "input": [
                {
                    "type": "user_input",
                    "content": [
                        {
                            "type": "text",
                            "text": "Transcribe this phone-audio utterance "
                            "verbatim. Reply with the transcript text only.",
                        },
                        self._audio_content(wav_bytes),
                    ],
                }
            ],
            "store": False,
        }
        texts = walk_collect(self._request(payload), "text")
        if not texts:
            raise GeminiError("transcription response carried no text")
        return texts[0][0].strip()

    def chat(self, system_prompt, turns):
        steps = []
        for role, text in turns:
            step_type = "user_input" if role == "caller" else "model_output"
            # Consecutive same-side turns merge into one step (the API
            # alternates user_input/model_output steps).
            if steps and steps[-1]["type"] == step_type:
                steps[-1]["content"][0]["text"] += f"\n{text}"
            else:
                steps.append(
                    {
                        "type": step_type,
                        "content": [{"type": "text", "text": text}],
                    }
                )
        if not steps or steps[-1]["type"] == "model_output":
            steps.append(
                {
                    "type": "user_input",
                    "content": [{"type": "text", "text": "(continue)"}],
                }
            )
        payload = {
            "model": self.config.llm_model,
            "input": steps,
            "system_instruction": f"{SYSTEM_PREAMBLE}\n\n{system_prompt}",
            "store": False,
        }
        texts = walk_collect(self._request(payload), "text")
        if not texts:
            raise GeminiError("chat response carried no text")
        return self._split_action(texts[-1][0].strip())

    def _split_action(self, text):
        action = None
        for directive in ("[action: transfer]", "[action: end]"):
            position = text.lower().rfind(directive)
            if position >= 0:
                action = directive[len("[action: ") : -1]
                text = (text[:position] + text[position + len(directive) :]).strip()
        return text, action

    def speak(self, text, language=None):
        payload = {
            "model": self.config.tts_model,
            "input": [
                {
                    "type": "user_input",
                    "content": [{"type": "text", "text": text}],
                }
            ],
            "response_format": {
                "type": "audio",
                "mime_type": "audio/wav",
                "sample_rate": 8000,
            },
            "generation_config": {
                "speech_config": [
                    {
                        "voice": self.config.voice,
                        "language": language or self.config.language,
                    }
                ]
            },
            "store": False,
        }
        audios = walk_collect(self._request(payload), "audio")
        if not audios:
            raise GeminiError("speech response carried no audio")
        data, mime = audios[0]
        return ensure_wav(base64.b64decode(data), mime)
