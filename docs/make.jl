using Documenter
using LocalSearchSolvers

makedocs(;
    modules = [LocalSearchSolvers],
    sitename = "LocalSearchSolvers.jl",
    remotes = nothing,
    checkdocs = :exports,
    format = Documenter.HTML(; prettyurls = false, edit_link = nothing, repolink = nothing),
    pages = ["Getting started" => "index.md", "Performance" => "performance.md",
        "Penalty libraries" => "penalties.md",
        "API index" => "api.md", "Types" => "types.md",
        "Functions" => "functions.md"]
)
