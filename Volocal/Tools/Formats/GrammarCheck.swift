import Foundation
import LlamaSwift

/// Runs a GBNF through llama.cpp's own grammar engine against a vocabulary (a `vocab_only` model load, no weights): does the
/// grammar parse, and how far does a given text get through it. Used by `ToolFormatTests` and the harness to prove a format's
/// grammar accepts its canonical calls and rejects bad ones before any model runs.
final class GrammarCheck {
    struct Result: Equatable {
        /// Tokens of the text the grammar let through.
        var consumed: Int
        var tokens: Int
        /// The grammar is finished after the whole text (an end-of-generation token is allowed).
        var complete: Bool
        var accepted: Bool { consumed == tokens }
    }

    private let model: OpaquePointer
    private let vocab: OpaquePointer
    private let n: Int

    init?(vocabPath: String) {
        LlamaLog.install()
        llama_backend_init()
        var p = llama_model_default_params()
        p.vocab_only = true
        guard let m = llama_model_load_from_file(vocabPath, p), let v = llama_model_get_vocab(m) else { return nil }
        model = m; vocab = v; n = Int(llama_vocab_n_tokens(v))
    }
    deinit { llama_model_free(model) }

    /// Nil when llama.cpp cannot parse the grammar.
    func run(_ grammar: String, _ text: String) -> Result? {
        guard let s = llama_sampler_init_grammar(vocab, grammar, "root") else { return nil }
        defer { llama_sampler_free(s) }
        let cap = text.utf8.count + 8
        var toks = [llama_token](repeating: 0, count: cap)
        let nt = Int(llama_tokenize(vocab, text, Int32(text.utf8.count), &toks, Int32(cap), false, true))
        guard nt >= 0 else { return nil }
        var data = [llama_token_data](repeating: llama_token_data(id: 0, logit: 0, p: 0), count: n)
        /// Whether `id` (or, for -1, any end-of-generation token) is allowed next.
        func allowed(_ id: Int) -> Bool {
            for i in 0..<n { data[i] = llama_token_data(id: Int32(i), logit: 0, p: 0) }
            return data.withUnsafeMutableBufferPointer { buf in
                var arr = llama_token_data_array(data: buf.baseAddress, size: n, selected: -1, sorted: false)
                llama_sampler_apply(s, &arr)
                if id >= 0 { return buf[id].logit > -Float.infinity }
                return (0..<n).contains { llama_vocab_is_eog(vocab, Int32($0)) && buf[$0].logit > -Float.infinity }
            }
        }
        for i in 0..<nt {
            guard allowed(Int(toks[i])) else { return Result(consumed: i, tokens: nt, complete: false) }
            llama_sampler_accept(s, toks[i])
        }
        return Result(consumed: nt, tokens: nt, complete: allowed(-1))
    }
}

extension GrammarCheck {
    /// What the lazy grammar of `spec` does with a generated text (V04d): each piece is tokenized on its own (special tokens parsed)
    /// and accepted in order; `accepted` counts the pieces' tokens llama.cpp let through.
    struct LazyResult: Equatable {
        var tokens: Int
        /// The grammar has started: a plain word is no longer allowed as the next token.
        var constrained: Bool
        /// An end-of-generation token is allowed next (the call is complete).
        var endAllowed: Bool
        /// The trigger token of the spec (nil when its literal is more than one token).
        var triggerToken: Int32?
    }

    func runLazy(_ spec: LlamaContext.ToolGrammarSpec, pieces: [String], probe: String = "zzzq") -> LazyResult? {
        guard let (s, trigger) = LlamaContext.makeLazyGrammar(vocab: vocab, spec) else { return nil }
        defer { llama_sampler_free(s) }
        func toks(_ text: String) -> [llama_token] {
            let cap = text.utf8.count + 8
            var out = [llama_token](repeating: 0, count: cap)
            let k = Int(llama_tokenize(vocab, text, Int32(text.utf8.count), &out, Int32(cap), false, true))
            return k > 0 ? Array(out.prefix(k)) : []
        }
        var data = [llama_token_data](repeating: llama_token_data(id: 0, logit: 0, p: 0), count: n)
        func mask() -> [Float] {
            for i in 0..<n { data[i] = llama_token_data(id: Int32(i), logit: 0, p: 0) }
            return data.withUnsafeMutableBufferPointer { buf in
                var arr = llama_token_data_array(data: buf.baseAddress, size: n, selected: -1, sorted: false)
                llama_sampler_apply(s, &arr)
                return buf.map(\.logit)
            }
        }
        var count = 0
        for piece in pieces {
            for t in toks(piece) {
                llama_sampler_accept(s, t)
                count += 1
            }
        }
        let m = mask()
        let word = toks(probe).first.map { Int($0) } ?? 0
        let end = (0..<n).contains { llama_vocab_is_eog(vocab, Int32($0)) && m[$0] > -Float.infinity }
        return LazyResult(tokens: count, constrained: m[word] == -Float.infinity, endAllowed: end, triggerToken: trigger)
    }
}
