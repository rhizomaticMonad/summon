# Third-Party Notices

Summon's own source code is covered by the root [LICENSE](LICENSE). The notices below cover components reused, adapted, linked, or downloaded on demand by Summon under their own licenses.

## Hex (Liquid Glass HUD View & Rim Shader)

Summon directly reuses and adapts the Liquid Glass HUD view, fixed `588 x 120` capsule optics, and Metal rim shader (`hex_hud.metal`, including the Sanguine, Pearl, and Prism presets) from [Hex](https://anoma.ly/hex/) (`https://github.com/anomalyco/hex`) inside `host/mac_host.m` (`kHexRimMetalSource` and `SMHudController`). Summon extends the shader with `SM_RIM_SOLAR`, `SM_RIM_AURORA`, `SM_RIM_COBALT`, `SM_RIM_CUSTOM` (custom RGB tinting), and `glow_gain`.

```text
MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Blood Standard Library and Packages

The Blood runtime, standard library, and UI packages (`ui`, `ui.app`) from `https://github.com/anomalyco/blood` are compiled into Summon.

```text
MIT License

Copyright (c) 2026 Anomaly

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## sherpa-onnx

Summon dynamically loads `libsherpa-onnx-c-api.dylib` from [k2-fsa/sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx), licensed under the Apache License 2.0:

https://github.com/k2-fsa/sherpa-onnx/blob/master/LICENSE

## ONNX Runtime

Bundled alongside sherpa-onnx as `libonnxruntime.dylib` (`https://github.com/microsoft/onnxruntime`), licensed under the MIT License:

https://github.com/microsoft/onnxruntime/blob/main/LICENSE

## Speech Model (Downloaded on Demand)

No model weights are bundled inside Summon. On first launch, Summon downloads `sherpa-onnx-nemo-streaming-fast-conformer-transducer-en-80ms-int8` from `k2-fsa/sherpa-onnx` releases (verified by SHA-256) into `~/.local/share/summon/model`. The upstream NVIDIA NeMo FastConformer model is governed by the license terms listed in its upstream model card:

https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models
