module PoolPublicationTests
using Test
import LocalSearchSolvers as LS
function config(score)
    LS.Configuration(true, Float64(score), LS.Dictionary([1], [score]))
end
@testset "Concurrent pool publication exposes complete snapshots" begin
    s = LS.solver()
    LS._replace_pool!(s, LS.pool(config(1000)))
    ready = Channel{Nothing}(3)
    go = Channel{Nothing}(1)
    tasks = Task[]
    for worker in 1:3
        push!(tasks,
            Threads.@spawn begin
                put!(ready, nothing)
                fetch(go)
                if worker <= 2
                    for i in 1:100
                        LS._consider_configuration!(s, config(1000 - 2i - worker))
                        i % 5 == 0 && yield()
                    end
                    true
                else
                    all_consistent = true
                    for _ in 1:1000
                        snapshot = LS._pool_snapshot(s)
                        all_consistent &= LS.best_value(snapshot) ==
                                          only(LS.best_values(snapshot))
                        yield()
                    end
                    all_consistent
                end
            end)
    end
    for _ in 1:3
        take!(ready)
    end
    put!(go, nothing)
    @test all(fetch, tasks)
    @test LS.best_value(s) == 798
    @test collect(LS.best_values(s)) == [798]
end

function local_trajectory(capacity)
    model = LS.model()
    LS.variable!(model, LS.domain(0:32))
    LS.objective!(model, x -> x[1])
    options = LS.Options(; solutions = capacity, process_threads_map = Dict(1 => 1),
        print_level = :silent, log_mode = :silent, log_to_file = false, progress_mode = :none)
    s = LS.solver(model; options, communication = Val(:local))
    LS.specialize!(s)
    LS.state!(s)
    return s
end

function rows(s)
    return [(only(c.values), c.solution, c.value)
            for c in LS._pool_snapshot(s).configurations]
end
function admissions!(s, incoming)
    LS._replace_pool!(s, LS.pool())
    for c in incoming
        LS._consider_configuration!(s, c)
    end
end
@testset "Private multi-solution admission agrees with ordinary publication" begin
    for capacity in (2, 8)
        s, reference = local_trajectory(capacity), local_trajectory(capacity)
        incoming = [LS.Configuration(feasible, Float64(score), LS.Dictionary([1], [id]))
                    for (id, score, feasible) in [
            (1, 3, false), (2, 2, false), (3, 4, true),
            (4, 4, true), (1, 4, true), (3, 1, true), (2, 0, false), (5, NaN, true),
            [(j, mod(3j, 7), true) for j in 6:30]...]]
        LS.bind_exclusive_frontier!(s)
        tied = LS._neighborhood_workspace(s.state).best_values
        @test (@allocated append!(tied, 0:33)) == 0
        empty!(tied)
        for candidate in incoming
            @test LS._consider_configuration!(s, candidate) ==
                  LS._consider_configuration!(reference, candidate)
            @test rows(s) == rows(reference)
        end
        admissions!(s, incoming)
        @test (@allocated admissions!(s, incoming)) == 0
        @test rows(s) == rows(reference)
        expected = rows(s)
        for c in incoming
            c.values[1] = 0
        end
        @test rows(s) == expected
    end
end
end
