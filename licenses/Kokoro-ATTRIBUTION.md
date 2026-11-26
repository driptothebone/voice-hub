# Kokoro model and dataset attribution

Voice Hub bundles `kokoro-v1.0.onnx` and `voices-v1.0.bin` from the
[Kokoro ONNX model-files-v1.0 release](https://github.com/thewh1teagle/kokoro-onnx/releases/tag/model-files-v1.0).
Their exact sizes and SHA-256 digests are pinned in the application's model manifest.
These are converted model/voice assets, not the original training recordings.

The upstream [Kokoro-82M model card](https://huggingface.co/hexgrad/Kokoro-82M/blob/f3ff3571791e39611d31c381e3a41a3af07b4987/README.md)
declares Apache-2.0 for the model. See [the full license](Apache-2.0.txt).
The card credits the model's training to `@rzvzn` and its architecture to
Li et al.'s [StyleTTS 2](https://github.com/yl4579/StyleTTS2) and
[ISTFTNet](https://arxiv.org/abs/2203.02395).
Voice Hub uses the published ONNX conversion; this notice does not claim
that Voice Hub trained the model or authored its voices.

## Training-data credits retained from upstream

The model card identifies these Creative Commons sources in Kokoro v1.0 training:

- **Koniwa, `tnc` collection** — Japanese readings by Television Nishinippon
  announcers, collected by the [Koniwa project](https://github.com/koniwa/koniwa).
  Audio license: [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
  [Original readings](https://www.tnc.co.jp/forchildren/roudoku).
- **The SIWIS French Speech Synthesis Database, 2016** — Junichi Yamagishi,
  Pierre-Edouard Honnet, Philip Garner, and Alexandros Lazaridis (2017).
  University of Edinburgh, Centre for Speech Technology Research.
  [Dataset and citation](https://doi.org/10.7488/ds/1705).
  Audio license: [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/),
  confirmed by the [depositor's license](https://datashare.ed.ac.uk/server/api/core/bitstreams/d7204860-2dc9-48e6-bb9a-604a3a49d9ce/content).

The upstream [voice listing](https://huggingface.co/hexgrad/Kokoro-82M/blob/f3ff3571791e39611d31c381e3a41a3af07b4987/VOICES.md)
also identifies these per-voice sources:

- `jf_gongitsune`: [Gongitsune, read by 津野瀬果絵](https://github.com/koniwa/koniwa/blob/master/source/tnc/tnc__gongitsune.txt).
- `jf_nezumi`: [Nezumi no Yomeiri, read by 佐藤有里香](https://github.com/koniwa/koniwa/blob/master/source/tnc/tnc__nezuminoyomeiri.txt).
- `jf_tebukuro`: [Tebukuro wo Kaini, read by 四位知加子](https://github.com/koniwa/koniwa/blob/master/source/tnc/tnc__tebukurowokaini.txt).
- `jm_kumo`: [Kumo no Ito, read by 田久保尚英](https://github.com/koniwa/koniwa/blob/master/source/tnc/tnc__kumonoito.txt).
- `ff_siwis`: the SIWIS database credited above.

The four Japanese recordings are the Koniwa tnc CC BY 3.0 material identified
above; the French source is CC BY 4.0. These are upstream training-source
associations, not claims that the speakers endorse this application.

These credits preserve the upstream model's disclosed training-data attribution.
Voice Hub does not distribute those original datasets. Their CC licenses are
distinct from the model's declared Apache license; this notice does not relicense
Voice Hub, imply endorsement, or certify rights in every item of training data.
The reviewed model repository lists no separate LICENSE or NOTICE file; this
document preserves the relevant model-card credits alongside the Apache text.
