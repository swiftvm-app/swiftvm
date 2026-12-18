// Look up the count once per build so reading a guide never sends a request to GitHub.
export async function githubStars(repository) {
    const { pathname } = new URL(repository)
    try {
        const response = await fetch(`https://api.github.com/repos${pathname}`, { signal: AbortSignal.timeout(2500) })
        if (response.ok) {
            const { stargazers_count: count } = await response.json()
            if (Number.isSafeInteger(count) && count >= 0) return count
        }
    } catch {
        // The site also builds offline.
    }
    return null
}
