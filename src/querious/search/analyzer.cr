module Querious
  module Search
    # Text analyzer performing Unicode lowercase normalization, alphanumeric
    # tokenization, optional English stop-word filtering, and lightweight
    # English suffix stemming.
    class Analyzer
      # Standard English stop words excluded when `remove_stopwords` is enabled.
      DEFAULT_STOPWORDS = Set{
        "a", "about", "above", "after", "again", "against", "all", "am", "an",
        "and", "any", "are", "as", "at", "be", "because", "been", "before",
        "being", "below", "between", "both", "but", "by", "can", "did", "do",
        "does", "doing", "down", "during", "each", "few", "for", "from",
        "further", "had", "has", "have", "having", "he", "her", "here", "hers",
        "herself", "him", "himself", "his", "how", "i", "if", "in", "into",
        "is", "it", "its", "itself", "just", "me", "more", "most", "my",
        "myself", "no", "nor", "not", "now", "of", "off", "on", "once", "only",
        "or", "other", "our", "ours", "ourselves", "out", "over", "own", "same",
        "she", "should", "so", "some", "such", "than", "that", "the", "their",
        "theirs", "them", "themselves", "then", "there", "these", "they",
        "this", "those", "through", "to", "too", "under", "until", "up", "very",
        "was", "we", "were", "what", "when", "where", "which", "while", "who",
        "whom", "why", "will", "with", "you", "your", "yours", "yourself",
        "yourselves",
      }

      getter? remove_stopwords : Bool
      getter? stem : Bool
      getter stopwords : Set(String)
      getter min_token_length : Int32

      def initialize(
        @remove_stopwords : Bool = true,
        @stem : Bool = true,
        @stopwords : Set(String) = DEFAULT_STOPWORDS,
        @min_token_length : Int32 = 1,
      )
      end

      # Analyzes `text` and returns the sequence of normalized terms.
      def tokenize(text : String) : Array(String)
        tokens = [] of String
        each_raw_token(text) do |raw, _pos|
          next if raw.size < @min_token_length
          next if @remove_stopwords && @stopwords.includes?(raw)
          term = @stem ? stem_word(raw) : raw
          tokens << term unless term.empty?
        end
        tokens
      end

      # Analyzes `text` and returns `{term, position}` pairs where `position` is
      # the zero-based original token index (preserving gaps across removed stop
      # words for accurate positional phrase matching).
      def tokenize_with_positions(text : String) : Array({String, Int32})
        tokens = [] of {String, Int32}
        each_raw_token(text) do |raw, pos|
          next if raw.size < @min_token_length
          next if @remove_stopwords && @stopwords.includes?(raw)
          term = @stem ? stem_word(raw) : raw
          tokens << {term, pos} unless term.empty?
        end
        tokens
      end

      # Splits and lowercases `text` into alphanumeric prefix tokens without
      # stemming or stop-word removal (used for prefix queries).
      def normalize_prefixes(text : String) : Array(String)
        prefixes = [] of String
        each_raw_token(text) do |raw, _pos|
          prefixes << raw unless raw.empty?
        end
        prefixes
      end

      # Lightweight Porter-inspired English suffix stemmer.
      def stem_word(word : String) : String
        return word if word.size <= 2

        w = word

        # Step 1a: Plurals
        if w.ends_with?("sses") && w.size > 4
          w = w[0...-2]
        elsif w.ends_with?("ies") && w.size > 3
          w = w[0...-2] # "queries" -> "queri", "entries" -> "entri"
        elsif (w.ends_with?("xes") || w.ends_with?("ches") || w.ends_with?("shes") || w.ends_with?("zes")) && w.size > 4
          w = w[0...-2] # "indexes" -> "index", "searches" -> "search", "batches" -> "batch"
        elsif w.ends_with?('s') && w.size > 3 && !w.ends_with?("ss") && !w.ends_with?("us") && !w.ends_with?("is")
          w = w[0...-1] # "databases" -> "database", "streams" -> "stream", "runs" -> "run"
        end

        # Step 1b: Past tense / progressive (-eed, -ed, -ing)
        if w.ends_with?("eed")
          base = w[0...-3]
          w = w[0...-1] if base.size >= 2 && contains_vowel?(base)
        elsif w.ends_with?("ed")
          base = w[0...-2]
          if base.size >= 2 && contains_vowel?(base)
            w = reduce_double_consonant(base)
          end
        elsif w.ends_with?("ing")
          base = w[0...-3]
          if base.size >= 2 && contains_vowel?(base)
            w = reduce_double_consonant(base)
          end
        end

        # Step 2: Common derivational suffixes
        w = strip_derivational_suffix(w)

        # Step 3: Trailing 'y' -> 'i' (so "query" matches "queries" -> "queri")
        if w.ends_with?('y') && w.size >= 4
          base = w[0...-1]
          w = "#{base}i" if contains_vowel?(base)
        end

        # Step 4: Trailing silent 'e' (so "database" and "databases" both -> "databas")
        if w.ends_with?('e') && w.size >= 5 && !w.ends_with?("ee")
          base = w[0...-1]
          w = base if contains_vowel?(base)
        end

        w
      end

      private def each_raw_token(text : String, & : String, Int32 ->) : Nil
        downcased = text.downcase
        pos = 0
        buf = String::Builder.new

        downcased.each_char do |ch|
          if ch.alphanumeric?
            buf << ch
          elsif !buf.empty?
            yield buf.to_s, pos
            buf = String::Builder.new
            pos += 1
          end
        end

        unless buf.empty?
          yield buf.to_s, pos
        end
      end

      private def contains_vowel?(s : String) : Bool
        s.each_char_with_index do |ch, idx|
          return true if ch == 'a' || ch == 'e' || ch == 'i' || ch == 'o' || ch == 'u'
          return true if ch == 'y' && idx > 0
        end
        false
      end

      private def consonant?(ch : Char) : Bool
        ch.ascii_letter? && ch != 'a' && ch != 'e' && ch != 'i' && ch != 'o' && ch != 'u'
      end

      private def reduce_double_consonant(stem : String) : String
        return stem if stem.size < 4
        last = stem[stem.size - 1]
        prev = stem[stem.size - 2]
        if last == prev && consonant?(last) && last != 'l' && last != 's' && last != 'z'
          stem[0...-1]
        else
          stem
        end
      end

      private def strip_derivational_suffix(w : String) : String
        if w.ends_with?("ational") && w.size >= 10
          base = w[0...-7]
          return "#{base}at" if contains_vowel?(base)
        elsif w.ends_with?("ization") && w.size >= 10
          base = w[0...-7]
          return "#{base}iz" if contains_vowel?(base)
        elsif w.ends_with?("fulness") && w.size >= 10
          base = w[0...-7]
          return "#{base}ful" if contains_vowel?(base)
        elsif w.ends_with?("ousness") && w.size >= 10
          base = w[0...-7]
          return "#{base}ous" if contains_vowel?(base)
        elsif w.ends_with?("iveness") && w.size >= 10
          base = w[0...-7]
          return "#{base}iv" if contains_vowel?(base)
        elsif w.ends_with?("ation") && w.size >= 8
          base = w[0...-5]
          return "#{base}at" if contains_vowel?(base)
        elsif w.ends_with?("ment") && w.size >= 8
          base = w[0...-4]
          return base if contains_vowel?(base)
        elsif w.ends_with?("ness") && w.size >= 7
          base = w[0...-4]
          return base if contains_vowel?(base)
        elsif w.ends_with?("able") && w.size >= 8
          base = w[0...-4]
          return base if contains_vowel?(base)
        elsif w.ends_with?("ible") && w.size >= 8
          base = w[0...-4]
          return base if contains_vowel?(base)
        elsif w.ends_with?("ally") && w.size >= 7
          base = w[0...-4]
          return base if contains_vowel?(base)
        elsif w.ends_with?("ly") && w.size >= 6
          base = w[0...-2]
          return base if contains_vowel?(base)
        end
        w
      end
    end
  end
end
