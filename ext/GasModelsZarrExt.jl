module GasModelsZarrExt

using Dates: UTC, now
using SHA: sha256
import GasModels
import GasModels: SteadyStateRecord
import ZarrCore
import ZarrZlib

include("../src/io/steady_state_zarr_storage.jl")

end
