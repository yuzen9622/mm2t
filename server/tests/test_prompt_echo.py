import io
import wave
from types import SimpleNamespace

from mm2t_server.engine import FasterWhisperEngine


def audio(value):
    data = io.BytesIO()
    with wave.open(data, "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", ""))
        wav.writeframes(value.to_bytes(2, "little") * 16000)
    data.seek(0)
    return data


class Decoder:
    def __init__(self, texts):
        self.calls = []
        self.texts = iter(texts)

    def transcribe(self, samples, **kwargs):
        self.calls.append(kwargs)
        segment = SimpleNamespace(text=next(self.texts), start=0, end=1, words=[])
        return iter([segment]), SimpleNamespace(language="zh", duration=1)


def engine(*texts):
    instance = FasterWhisperEngine.__new__(FasterWhisperEngine)
    instance.model_id = "test"
    instance._batch_size = 16
    instance._model = Decoder(texts)
    return instance


def test_silent_clip_never_prompts_the_model():
    model = engine()
    assert model.transcribe(audio(0), None, ["甲", "乙"]).segments == []
    assert not model._model.calls


def test_verify_list_without_either_prompt_once():
    model = engine("台北、LUNARIA。今天", "今天")
    result = model.transcribe(audio(500), "zh", ["台北", "Lunaria"], "上一段")
    assert result.segments[0].text == "今天"
    first, retry = model._model.calls
    assert first["hotwords"] == "台北, Lunaria"
    assert retry["hotwords"] is None and retry["initial_prompt"] is None


def test_spoken_terms_survive_confirmation():
    model = engine("台北、Lunaria", "台北、Lunaria")
    result = model.transcribe(audio(500), "zh", ["台北", "Lunaria"])
    assert result.segments[0].text == "台北、Lunaria"
    assert len(model._model.calls) == 2


def test_one_term_does_not_trigger_retry_or_default_prompt():
    model = engine("今天到台北")
    model.transcribe(audio(500), "zh", ["台北", "Lunaria"])
    assert len(model._model.calls) == 1
    assert model._model.calls[0]["initial_prompt"] is None
