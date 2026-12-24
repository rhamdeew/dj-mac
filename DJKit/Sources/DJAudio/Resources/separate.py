"""Local Demucs worker. Input and output use planar stereo Float32 at the deck's sample rate."""
import sys
from pathlib import Path

import numpy as np
import torch
from demucs.api import Separator
from julius import resample_frac


@torch.inference_mode()
def separate(folder: Path, rate: int):
    torch.set_num_threads(2)
    model = Separator(model="htdemucs", shifts=0, device="cpu")
    source = torch.from_numpy(np.fromfile(folder / "input.f32", dtype="<f4").reshape(2, -1))
    frames = source.shape[-1]
    _, stems = model.separate_tensor(source, sr=rate)
    # Keep the fourth part as the exact remainder in the player. No per-stem normalization.
    with (folder / "parts.f32").open("wb") as output:
        for name in ("vocals", "drums", "bass"):
            part = stems[name]
            if model.samplerate != rate:
                part = resample_frac(part, model.samplerate, rate)
            if part.shape[-1] < frames:
                part = torch.nn.functional.pad(part, (0, frames - part.shape[-1]))
            data = part[:, :frames].contiguous().numpy()
            if not np.isfinite(data).all():
                raise ValueError("Invalid stem samples")
            data.tofile(output)


if __name__ == "__main__":
    separate(Path(sys.argv[1]), int(sys.argv[2]))
