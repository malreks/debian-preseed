"""Small in-memory index; fixed bounds, stable ranking and content snippets."""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import re
import unicodedata


def normalize(source: str) -> str:
    return unicodedata.normalize('NFKC', source).casefold()


def tokens(source: str) -> list[str]:
    return re.findall(r'\w+', normalize(source), re.UNICODE)[:64]


@dataclass(frozen=True)
class Result:
    id: str
    score: int
    snippet: str


class SearchIndex:
    def __init__(self, catalog):
        self.catalog = catalog
        self.documents = {}
        self._normalized = {}
        self._prefixes = {}
        for article in catalog.articles.values():
            if article.error:
                continue
            counts = Counter()
            for value, weight in ((article.title, 20), (article.summary, 8), (' '.join(article.keywords), 12), (article.content, 1)):
                # Do not apply the query token limit to article contents.
                normalized = normalize(value)
                for token, count in Counter(re.findall(r'\w+', normalized)).items():
                    counts[token] += weight * min(count, 8)
            self.documents[article.id] = counts
            # Article text and metadata are immutable after Catalog.load().
            # Keep their normalized forms so a search never walks the full
            # document more than once per query.
            display = article.content.replace('\n', ' ')
            normalized_display = ''.join(normalize(char) for char in display)
            offsets = []
            for index, char in enumerate(display):
                offsets.extend([index] * len(normalize(char)))
            self._normalized[article.id] = {
                'title': normalize(article.title),
                'content': normalize(article.content),
                'display': display,
                'display_normalized': normalized_display,
                'display_offsets': offsets,
            }
            for token in counts:
                # Prefix entries contain only the bounded vocabulary of this
                # article.  They avoid repeatedly scanning every token while
                # preserving the historical startswith matching semantics.
                for length in range(1, min(len(token), 32) + 1):
                    self._prefixes.setdefault(token[:length], set()).add(article.id)

    def search(self, query: str) -> list[Result]:
        words = list(dict.fromkeys(tokens(query[:200])))[:12]
        if not words:
            return []
        results = []
        candidates = set().union(*(self._prefixes.get(word, set()) for word in words))
        for aid in candidates:
            counts = self.documents[aid]
            scores = [sum(weight if token == word else max(1, weight // 3)
                          for token, weight in counts.items() if token.startswith(word)) for word in words]
            if not all(scores):
                continue
            article = self.catalog.articles[aid]
            cached = self._normalized[aid]
            score = sum(scores) + (100 if normalize(query) in cached['title'] else 0)
            source = cached['display']
            positions = [cached['display_normalized'].find(word) for word in words]
            normalized_start = max(0, min((p for p in positions if p >= 0), default=0) - 50)
            offsets = cached['display_offsets']
            start = offsets[normalized_start] if normalized_start < len(offsets) else 0
            snippet = ('…' if start else '') + source[start:start + 220] + ('…' if start + 220 < len(source) else '')
            results.append(Result(aid, score, snippet or article.summary))
        return sorted(results, key=lambda r: (-r.score, self.catalog.articles[r.id].order, r.id))[:100]
