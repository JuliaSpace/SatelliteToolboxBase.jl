## Description #############################################################################
#
# Entry point of the test suite.
#
############################################################################################

using Test

using Dates
using Downloads
using LinearAlgebra
using Sockets

using Aqua
using JET
using SatelliteToolboxBase
using StaticArrays

@testset "Downloads" verbose = true begin
    include("./downloads.jl")
end

@testset "Ellipsoids" verbose = true begin
    include("./ellipsoid.jl")
end

@testset "Helpers" verbose = true begin
    include("./helpers.jl")
end

@testset "Interfaces" verbose = true begin
    include("./interfaces.jl")
end

@testset "Orbit" verbose = true begin
    @testset "Keplerian Elements" verbose = true begin
        include("./orbit/keplerian_elements.jl")
    end

    @testset "Equinoctial Elements" verbose = true begin
        include("./orbit/equinoctial_elements.jl")
    end

    @testset "Alternate Equinoctial Elements" verbose = true begin
        include("./orbit/alternate_equinoctial_elements.jl")
    end

    @testset "Orbit State Vector" verbose = true begin
        include("./orbit/orbit_state_vector.jl")
    end

    @testset "Conversions between Orbit Anomalies" verbose = true begin
        include("./orbit/anomalies.jl")
    end

    @testset "Conversions between Orbit Representations" verbose = true begin
        include("./orbit/conversions.jl")
    end
end

@testset "Show" verbose = true begin
    include("./show.jl")
end

@testset "Storage" verbose = true begin
    include("./storage.jl")
end

@testset "Time" verbose = true begin
    @testset "Julian Day" verbose = true begin
        include("./time/julian_day.jl")
    end

    @testset "Greenwich Mean Sidereal Time (GMST)" verbose = true begin
        include("./time/gmst.jl")
    end

    @testset "Issues" verbose = true begin
        include("./time/issues.jl")
    end
end

@testset "Issues" verbose = true begin
    include("./issues.jl")
end

@testset "Quality" verbose = true begin
    include("./quality.jl")
end
