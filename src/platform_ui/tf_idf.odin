// Ported from vscode/src/vs/base/common/tfIdf.ts (MIT)
package platform_ui

import "core:math"
import "core:slice"
import "core:unicode"
import "core:unicode/utf8"
import "hc:base"

@(private = "file")
Tf_Idf_Chunk :: struct {
	text:  string, // owned
	terms: map[string]int, // occurrences by term; the keys are owned
}

@(private = "file")
Tf_Idf_Document :: struct {
	key:    string, // owned
	chunks: []Tf_Idf_Chunk,
}

Tf_Idf_Score :: struct {
	key:   string, // borrowed from the calculator
	score: f64, // unbounded, or from 0 to 1 after normalize_tf_idf_scores
}

// Term frequency times inverse document frequency for documents of one or more chunks of text. Make it with tf_idf_init.
Tf_Idf_Calculator :: struct {
	documents:         base.Js_Map(string, ^Tf_Idf_Document),
	chunk_occurrences: map[string]int, // the number of chunks that contain a term; the keys are owned
	chunk_count:       int,
}

tf_idf_init :: proc(c: ^Tf_Idf_Calculator) {
	base.js_map_init(&c.documents, heap())
	c.chunk_occurrences.allocator = heap()
}

tf_idf_destroy :: proc(c: ^Tf_Idf_Calculator) {
	for key in base.js_map_keys(&c.documents, context.temp_allocator) do tf_idf_delete_document(c, key)
	base.js_map_destroy(&c.documents)
	delete(c.chunk_occurrences)
}

// Calls back for each word of at least 3 letters or digits that starts with a letter, and for the parts of camel case words. The terms
// are in lower case and in the temp allocator.
@(private = "file")
split_terms :: proc(input: string, data: rawptr, call: proc(data: rawptr, term: string)) {
	is_word_part :: proc(r: rune) -> bool {return unicode.is_letter(r) || r >= '0' && r <= '9'}
	is_ascii_word :: proc(r: rune) -> bool {return r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r == '_'}
	normalize :: proc(term: string) -> string {return base.text_to_lower_case(term, context.temp_allocator)}
	has_three_letters :: proc(part: string) -> bool {
		run := 0
		for r in part {
			run = run + 1 if unicode.is_letter(r) else 0
			if run == 3 do return true
		}
		return false
	}

	previous: rune // 0 at the start
	for i := 0; i < len(input); {
		first, size := utf8.decode_rune(input[i:])
		// The word boundary of regular expressions only knows ASCII words.
		if !unicode.is_letter(first) || is_ascii_word(previous) == is_ascii_word(first) {
			previous = first
			i += size
			continue
		}
		// The longest match that ends at a word boundary
		end, count := 0, 0
		last := rune(0)
		for j := i; j <= len(input); {
			r, n := rune(0), 1
			if j < len(input) do r, n = utf8.decode_rune(input[j:])
			if count >= 3 && is_ascii_word(last) != is_ascii_word(r) do end = j
			if j == len(input) || !is_word_part(r) do break
			last = r
			count += 1
			j += n
		}
		if end == 0 {
			previous = first
			i += size
			continue
		}
		word := input[i:end]
		call(data, normalize(word))
		start := 0
		for k in 1 ..= len(word) {
			if k < len(word) && !(word[k - 1] >= 'a' && word[k - 1] <= 'z' && word[k] >= 'A' && word[k] <= 'Z') do continue
			if k == len(word) && start == 0 do break // not camel case
			part := word[start:k]
			start = k
			if has_three_letters(part) do call(data, normalize(part))
		}
		previous, _ = utf8.decode_last_rune(word)
		i = end
	}
}

@(private = "file")
Term_Count :: struct {
	term:  string,
	count: int,
}

@(private = "file")
count_terms :: proc(input: string) -> []Term_Count { // temp
	counts := make([dynamic]Term_Count, context.temp_allocator)
	split_terms(input, &counts, proc(data: rawptr, term: string) {
		counts := (^[dynamic]Term_Count)(data)
		for &c in counts do if c.term == term {
			c.count += 1
			return
		}
		append(counts, Term_Count{term, 1})
	})
	return counts[:]
}

// Whether the document has this text as its only chunk
tf_idf_has_text :: proc(c: ^Tf_Idf_Calculator, key, text: string) -> bool {
	doc, ok := base.js_map_get(&c.documents, key)
	return ok && len(doc.chunks) == 1 && doc.chunks[0].text == text
}

// Adds or replaces a document.
tf_idf_update_document :: proc(c: ^Tf_Idf_Calculator, key: string, chunks: []string) {
	tf_idf_delete_document(c, key)
	doc := make_new(Tf_Idf_Document)
	doc.key = clone(key)
	doc.chunks = make([]Tf_Idf_Chunk, len(chunks), heap())
	for text, i in chunks {
		chunk := &doc.chunks[i]
		chunk.text = clone(text)
		chunk.terms.allocator = heap()
		for t in count_terms(text) {
			chunk.terms[clone(t.term)] = t.count
			if occurrences, ok := &c.chunk_occurrences[t.term]; ok do occurrences^ += 1
			else do c.chunk_occurrences[clone(t.term)] = 1
		}
	}
	c.chunk_count += len(chunks)
	base.js_map_set(&c.documents, doc.key, doc)
}

tf_idf_delete_document :: proc(c: ^Tf_Idf_Calculator, key: string) {
	doc, ok := base.js_map_delete(&c.documents, key)
	if !ok do return
	c.chunk_count -= len(doc.chunks)
	for chunk in doc.chunks {
		for term in chunk.terms {
			if occurrences, found := &c.chunk_occurrences[term]; found {
				occurrences^ -= 1
				if occurrences^ <= 0 {
					owned, _ := delete_key(&c.chunk_occurrences, term)
					drop(owned)
				}
			}
			drop(term)
		}
		delete(chunk.terms)
		drop(chunk.text)
	}
	delete(doc.chunks, heap())
	drop(doc.key)
	free(doc, heap())
}

// One score for each chunk that has something in common with the query, in the order of the documents. Temp allocator.
tf_idf_calculate_scores :: proc(c: ^Tf_Idf_Calculator, query: string, token: base.Cancellation_Token = nil) -> []Tf_Idf_Score {
	Weight :: struct {
		term:        string,
		idf, weight: f64,
	}
	weights := make([dynamic]Weight, context.temp_allocator)
	for t in count_terms(query) {
		occurrences := c.chunk_occurrences[t.term]
		if occurrences == 0 do continue
		idf := math.ln(f64(c.chunk_count + 1) / f64(occurrences))
		if idf > 0 do append(&weights, Weight{t.term, idf, f64(t.count) * idf})
	}
	scores := make([dynamic]Tf_Idf_Score, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, doc in base.js_map_next(&c.documents, &cursor) {
		if base.cancellation_token_is_cancellation_requested(token) do return nil
		for chunk in doc.chunks {
			sum := 0.0
			for w in weights do sum += f64(chunk.terms[w.term]) * w.idf * w.weight
			if sum > 0 do append(&scores, Tf_Idf_Score{doc.key, sum})
		}
	}
	return scores[:]
}

// Makes the scores numbers from 0 to 1 and sorts them, the best first.
normalize_tf_idf_scores :: proc(scores: []Tf_Idf_Score) {
	slice.stable_sort_by(scores, proc(a, b: Tf_Idf_Score) -> bool {return a.score > b.score})
	if len(scores) == 0 || scores[0].score <= 0 do return
	best := scores[0].score
	for &s in scores do s.score /= best
}
