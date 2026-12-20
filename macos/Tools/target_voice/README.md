# Target-voice separation replay (experimental, local only)

This is a research runner, **not part of the app's automatic diarizer**. It tests whether an existing microphone word can be assigned to an editable other-voice group. It does not classify television, identify the other person, learn a new voiceprint, or delete an original recording. The app's confirmed speaker-deletion safety fix does not depend on either separation model.

## Replay

On macOS, run these commands from the repository’s `macos/` directory. Supply a fresh output directory on the external volume. Python needs PyTorch, NumPy, and SciPy. Swift uses the project's installed Nemotron, ERes2NetV2 and Breeze GGML models. `--speaker-library` is the local project's `mm2t_speaker_create/embed/destroy` C ABI as a dylib. For example, on Apple silicon after `swift build`, `clang++ -dynamiclib -Wl,-u,_mm2t_speaker_create .build/debug/libMM2TSpeaker.a -framework Accelerate -framework CoreML -framework Foundation -o /path/to/lib-speaker.dylib`. The runner does not fetch weights or call an ASR service.

```sh
python -I Tools/target_voice/run_paired.py \
  --fixtures /path/to/labelled-meeting-fixtures \
  --output /path/to/new-empty-run \
  --models /path/to/installed-models \
  --architecture /path/to/torchaudio-v2.8.0-conv_tasnet.py \
  --conv-weights /path/to/conv_tasnet_base_libri2mix.pt \
  --beam-weights /path/to/99epoch.pth \
  --speaker-library /path/to/lib-speaker.dylib
```

`controlled.json` must list `id` (meeting UUID), `enrollment` (a local mono 16 kHz PCM16 WAV filename) and `mode`. `old/<id>/` contains a completed mm2t `meeting.json`, `mic.wav`, and `remote.wav`. Do not pass a live app library as the output. The runner creates separate meeting libraries, re-runs the shipping diarizer for the baseline, and retains the **same raw word timestamps** in both paths. Source labels are not proposer inputs.

- `extract.py` estimates two waveforms. ERes2NetV2 must verify exactly one as enrolled before ASR uses that pair. `residual.py` subtracts the scaled target estimate from the same-band mixture so quiet material isn't implicitly thrown away. Independent ASR gain is not used to decide dominance.
- `speakerbeam.py` implements the enrollment-conditioned checkpoint directly in PyTorch: all state-dict tensors must be consumed. `dual.py` conditions on the enrolled voice and an acoustically distinct microphone exemplar from the baseline, when available. It forms complementary masks; the exemplar's own time span cannot justify reassigning its words. A lower rival match can indicate a reviewable *other voice*, not a named person.
- The opt-in Swift probes decode each estimated stem with the installed Breeze recognizer, match time-local character sequences to the **existing** words, and abstain on unsupported text. `evidence.py` also considers sustained dominance on linear, verified two-reference estimates. `review.py` prevents a forced two-source decomposition from moving solo owner speech just because its residual is nonempty. `fuse.py` abstains on conflicting proposals.
- `materialize.py` produces a **copy**, with one editable group per contiguous suggested run rather than merging unrelated passages into one person. Ambiguous cross-track or duplicate word keys are left alone. `review/delete-outcomes.json` records actual calls to `SpeakerEditing.delete`, persisted word retention, and whether the remote transcription changed. An empty list means **no deletable suggestions**, not a successful deletion test.

## Model provenance

- [torchaudio Conv-TasNet Libri2Mix bundle](https://docs.pytorch.org/audio/stable/generated/torchaudio.pipelines.CONVTASNET_BASE_LIBRI2MIX.html), 8 kHz; [v2.8.0 definition](https://raw.githubusercontent.com/pytorch/audio/v2.8.0/src/torchaudio/models/conv_tasnet.py) and [weights](https://download.pytorch.org/torchaudio/models/conv_tasnet_base_libri2mix.pt). The definition and checkpoint are hash-checked before use.
- [Wangyou Zhang / ESPnet TD-SpeakerBeam LibriMix](https://huggingface.co/espnet/Wangyou_Zhang_librimix_train_enh_tse_td_speakerbeam_raw), model card license CC BY 4.0, revision `0c7e30518719f3208c81042a869fea6b886a9871`, `exp/enh_train_raw/99epoch.pth`. The runner verifies its hash and loads only weights (`weights_only=True`).

No weights, reference voiceprints or meeting recordings are bundled. Stem names are estimates. In particular, an unidentified stem is not proof that its words belong to someone else; never enable automatic deletion based on this prototype.
