"""Makes the models for the browser. `build.sh` runs it.

    prepare.py <folder with the downloads> <folder for the result>

Their weights are stored with 16 instead of 32 bits. `src/model.rs` describes the files and makes
them longer again. They also get more outputs, see `with_stops`.
"""

import struct
import sys
from pathlib import Path

import numpy as np
import onnx
import yaml

TOO_SHORT = 64
"""What has fewer bytes could be found in the wrong place, and saves nothing."""


STOP = 40


def with_stops(model: onnx.ModelProto) -> onnx.ModelProto:
    """Also has a value of every 40th layer as an output, in front of the real one.

    rten finds out what to calculate by going back from each output, and calls itself for each one.
    The models have about 500, which is too deep for the small stack of a worker in Safari. This way
    it never has to go back further than to the last stop.
    """
    graph = onnx.shape_inference.infer_shapes(model).graph
    types = {value.name: value.type.tensor_type.elem_type for value in graph.value_info}
    depth: dict[str, int] = {}
    stops: list[str] = []
    for node in model.graph.node:
        layer = 1 + max((depth.get(name, 0) for name in node.input), default=0)
        depth |= dict.fromkeys(node.output, layer)
        if layer % STOP == 0:
            stops += [name for name in node.output if types.get(name) == onnx.TensorProto.FLOAT]
    stops.sort(key=lambda name: depth[name])
    [real] = model.graph.output
    outputs = [
        *(onnx.helper.make_tensor_value_info(name, onnx.TensorProto.FLOAT, None) for name in stops),
        onnx.ValueInfoProto.FromString(real.SerializeToString()),
    ]
    del model.graph.output[:]
    model.graph.output.extend(outputs)
    return model


def pieces(model: bytes) -> list[bytes]:
    """The model, with every second piece in 16 bits."""
    graph = onnx.load_from_string(model).graph
    constants = [a.t for node in graph.node for a in node.attribute if a.HasField("t")]
    weights = [
        tensor.raw_data
        for tensor in [*constants, *graph.initializer]
        if tensor.data_type == onnx.TensorProto.FLOAT and len(tensor.raw_data) >= TOO_SHORT
    ]
    places: list[tuple[int, int]] = []
    for raw in weights:
        start = model.index(raw)
        # The same numbers can be there twice.
        while any(start < end and start + len(raw) > begin for begin, end in places):
            start = model.index(raw, start + 1)
        places.append((start, start + len(raw)))
    found, at = [], 0
    for start, end in sorted(places):
        numbers = np.frombuffer(model[start:end], "<f4")
        short = numbers.astype("<f2")
        if not np.isfinite(short).all():
            sys.exit("A weight is too large for 16 bits")
        found += [model[at:start], short.tobytes()]
        at = end
    return [*found, model[at:]]


def write(model: Path, characters: list[str], to: Path) -> None:
    whole = with_stops(onnx.load(model)).SerializeToString()
    parts = ["\n".join(characters).encode(), *pieces(whole)]
    to.write_bytes(b"TKM1" + b"".join(struct.pack("<I", len(part)) + part for part in parts))
    print(f"{to.name}: {model.stat().st_size / 1e6:.1f} MB, now {to.stat().st_size / 1e6:.1f} MB")


def main(downloads: Path, out: Path) -> None:
    write(downloads / "find.onnx", [], out / "find.model")
    settings = yaml.safe_load((downloads / "read.yml").read_text("utf-8"))
    characters = [str(it) for it in settings["PostProcess"]["character_dict"]]
    write(downloads / "read.onnx", characters, out / "read.model")


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
