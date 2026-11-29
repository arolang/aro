# ARO-0001: Language Fundamentals

* Proposal: ARO-0001
* Author: ARO Language Team
* Status: **Implemented**

## Abstract

This proposal defines the foundational syntax and semantics of ARO (Action-Result-Object), a declarative domain-specific language for expressing business features as structured statements. ARO combines natural language readability with formal precision, enabling specifications that read like English sentences while remaining machine-parseable.

## Introduction

ARO follows the Feature Driven Development methodology where business features are expressed as Action-Result-Object statements. Each statement describes what action to perform, what result to produce, and what object to operate upon.

### Design Goals

1. **Readability**: Specifications read like natural English sentences
2. **Formality**: Precise syntax enables machine parsing and code generation
3. **Simplicity**: Minimal syntax with maximum expressiveness
4. **Traceability**: Direct mapping between specification and implementation

### Program Structure

An ARO program consists of feature sets, each containing statements:

```
+----------------------------------------------------------+
|                    ARO Program                            |
|                                                           |
|  +------------------------+  +------------------------+   |
|  |  Feature Set           |  |  Feature Set           |   |
|  |  (Name: Activity)      |  |  (Name: Activity)      |   |
|  |                        |  |                        |   |
|  |  +------------------+  |  |  +------------------+  |   |
|  |  | Statement 1      |  |  |  | Statement 1      |  |   |
|  |  +------------------+  |  |  +------------------+  |   |
|  |  | Statement 2      |  |  |  | Statement 2      |  |   |
|  |  +------------------+  |  |  +------------------+  |   |
|  |  | ...              |  |  |  | ...              |  |   |
|  |  +------------------+  |  |  +------------------+  |   |
|  +------------------------+  +------------------------+   |
+----------------------------------------------------------+
```

---

## Lexical Structure

### 1. Character Set

ARO source files are encoded in UTF-8:

```ebnf
letter          = "A" ... "Z" | "a" ... "z" ;
digit           = "0" ... "9" ;
alphanumeric    = letter | digit ;
whitespace      = " " | "\t" | "\n" | "\r" ;
```

### 2. Identifiers

Identifiers name variables, feature sets, and other program elements:

```ebnf
identifier          = letter , { alphanumeric } ;
compound_identifier = identifier , { "-" , identifier } ;
```

**Examples:**
```
user
incoming-request
password-hash
OAuth2-token
```

**Conventions:**
- Use lowercase with hyphens for multi-word identifiers
- Start with a letter (not a number)
- Case-sensitive: `User` and `user` are different identifiers

### 3. Keywords

Reserved words:
```
as          (* publish statement *)
true false  (* boolean literals *)
null        (* null literal *)
and or not  (* logical operators *)
is          (* type/equality check *)
exists      (* existence check *)
contains    (* containment check *)
matches     (* pattern matching *)
```

### 4. Articles

English articles enhance readability:

```ebnf
article = "a" | "an" | "the" ;
```

Articles are syntactic elements for readability and do not affect semantics.

### 5. Prepositions

Prepositions connect ARO components and carry semantic meaning:

```ebnf
preposition = "from" | "for" | "against" | "to" | "into"
            | "via" | "with" | "on" | "at" | "by" ;
```

| Preposition | Semantic Meaning |
|-------------|------------------|
| `from` | Source/origin (external input) |
| `for` | Purpose/target |
| `against` | Comparison target |
| `to` | Destination |
| `into` | Transformation target |
| `via` | Through/using |
| `with` | Accompaniment/using |
| `on` | Location/attachment (e.g., "on port 8080") |
| `at` | Location/path (e.g., "at the path") |
| `by` | Delimiter/criterion (e.g., "by /pattern/") |

### 6. Delimiters

```ebnf
left_paren   = "(" ;
right_paren  = ")" ;
left_brace   = "{" ;
right_brace  = "}" ;
left_angle   = "<" ;
right_angle  = ">" ;
left_bracket = "[" ;
right_bracket = "]" ;
colon        = ":" ;
dot          = "." ;
hyphen       = "-" ;
comma        = "," ;
```

### 7. Comments

ARO supports two comment styles:

```ebnf
block_comment = "(*" , { any_character } , "*)" ;
line_comment  = "//" , { any_character - newline } , newline ;
```

**Examples:**
```aro
(* This is a block comment
   spanning multiple lines *)

// This is a line comment
```

### 8. Whitespace

Whitespace separates tokens but is otherwise insignificant. Multiple whitespace characters are equivalent to one.

---

## ARO Statement Syntax

The fundamental construct of ARO is the Action-Result-Object statement:

```ebnf
aro_statement = action_clause , result_clause , object_clause , "." ;

action_clause = "<" , action_verb , ">" ;
result_clause = [ article ] , "<" , qualified_noun , ">" ;
object_clause = preposition , [ article ] , "<" , qualified_noun , ">" ;
```

**Syntax:**
```
Action [article] <result: qualifier> preposition [article] <object: qualifier>.
```

**Example:**
```aro
Extract the <user: identifier> from the <incoming-request: parameters>.
```

### Statement Components

| Component | Description |
|-----------|-------------|
| Action | Verb describing what to do |
| Result | What is produced (the output) |
| Object | What is operated upon (the input) |

### Result and Object Descriptors

Both result and object use the qualified noun syntax:

```ebnf
qualified_noun = noun_base , [ ":" , specifier_list ] ;
noun_base      = compound_identifier ;
specifier_list = specifier , { specifier } ;
specifier      = compound_identifier ;
```

**Syntax:**
```
<base: specifier1 specifier2 ...>
```

**Examples:**
```
<user>                          (* simple noun *)
<user: identifier>              (* with one specifier *)
<user: first-name last-name>    (* with multiple specifiers *)
<incoming-request: parameters>  (* compound base with specifier *)
```

**Semantics:**
- The `base` identifies the primary concept (becomes the variable name)
- Specifiers refine, qualify, or select an operation for the base

### Action Classification

Actions are classified by data flow direction:

#### Request Actions (External -> Internal)

Fetch data from external sources:

| Verb | Description |
|------|-------------|
| `Extract` | Pull data from a structured source |
| `Parse` | Interpret structured data |
| `Retrieve` | Fetch from a repository |
| `Fetch` | Get from a remote source |
| `Read` | Read from storage |
| `Receive` | Accept incoming data |
| `Get` | General acquisition |
| `Load` | Load into memory |

#### Own Actions (Internal -> Internal)

Process data internally:

| Verb | Description |
|------|-------------|
| `Compute` | Calculate a value |
| `Validate` | Check validity |
| `Compare` | Compare values |
| `Transform` | Convert format |
| `Filter` | Select subset |
| `Sort` | Order elements |
| `Merge` | Combine data |
| `Create` | Instantiate new |
| `Update` | Modify existing |
| `Delete` | Remove |

#### Response Actions (Internal -> External)

Output data externally:

| Verb | Description |
|------|-------------|
| `Return` | Send as response |
| `Throw` | Raise an error |
| `Send` | Transmit data |
| `Write` | Write to storage |
| `Store` | Persist data |
| `Log` | Record for audit |
| `Notify` | Alert user/system |

#### Export Actions

Make available beyond the current execution:

| Verb | Description |
|------|-------------|
| `Publish` | Export a variable to the business activity |
| `Emit` | Publish a domain event |
| `Commit`, `Push`, `Tag` | Export to version control |
| `Schedule` | Hand work to the scheduler |

`Emit` was listed under Response here until GitLab #831; `EmitAction` declares
`.export`. The reverse mismatch is also real and is *not* fixed here: `Store`,
`Log`, `Send` and `Write` read as exports but declare `.response`, and roles
drive data-flow analysis, so changing one is a behavioural change rather than a
documentation fix. ARO-0004 §2.4 records that decision and GitLab #480 tracks
it. §11 of ARO-0004 is generated from the code and is the authority on any
individual action's role.

#### Server Actions

Manage services and the application lifecycle: `Start`, `Stop`, `Listen`,
`Connect`, `Close`, `WaitForEvents` (`Keepalive`), `Copy`, `Move`, `Make`.
There are **five** roles, not four.

---

## Feature Sets

A feature set groups related statements under a name and business activity:

```ebnf
feature_set = "(" , feature_set_name , ":" , business_activity , ")" ,
              "{" , { statement } , "}" ;

feature_set_name   = identifier_sequence ;
business_activity  = identifier_sequence ;
identifier_sequence = header_word , { header_word } ;
header_word         = word , { "-" , ( word | digits ) } ;
word                = ? any lexeme of word shape, keywords included ? ;
```

#### A header is prose

`word` is deliberately wider than `identifier`. Between `(` and `)` an author
is naming their own domain, and the language reserves nothing there: `(Break
Room Booking: Env Require)`, `(Order Each Item: Warehouse)` and `(Access Guard:
Security)` are all ordinary headers, even though `Break`, `Require`, `Each` and
`Guard` begin statements elsewhere.

A keyword's reserved meaning belongs where a statement can start, and no
statement can start inside a header. The sequence ends at `:` or `)`, which are
punctuation rather than words; a literal is not a word either, so `(Demo 42:
Activity)` remains an error rather than being absorbed into the name.

After a hyphen, though, an unsigned integer continues the word:
`(double-test-2: Demo Test)` and `(step-1-of-3: Onboarding)` are headers
named `double-test-2` and `step-1-of-3`. The lexer still reads that `2` as a
number — after a word, `-` is the binary operator, which is what keeps
`<a>-2` a subtraction in a statement — and the header joins it back, since
nothing but the rest of the name can follow a hyphen there (GitLab #952).

A name chosen in a header has to be nameable everywhere else, so the same rule
holds for the name directly inside a reference's angle brackets: in `<step-2>`,
`<step-2: result>` and `<step-1-of-3>`, an unsigned integer after a hyphen,
followed by `>`, `:` or another hyphen, is part of the name. A test can
therefore write `When the <x> from the <step-2>.` (GitLab #954). Nothing
arithmetic can happen inside the brackets, so this takes nothing away:
`<a>-2`, `<a> - 2` and `<step-2>-2` are subtractions, because their `-` comes
after the closing `>`. Bare names outside brackets — object keys, `where`
fields, loop variables — keep the stricter rule.

This matters beyond convenience, because a header that fails to parse takes its
whole feature set with it — an application whose entry point is spelled
`(Application-Start: Env Require)` was reported as having no entry point at all
(GitLab #855, and #584 before it).

**Syntax:**
```aro
(Feature Set Name: Business Activity) {
    <statements>
}
```

**Example:**
```aro
(User Authentication: Security and Access Control) {
    Extract the <credentials> from the <request: body>.
    Validate the <credentials> for the <authentication>.
    Return an <OK: status> for the <authentication>.
}
```

### Business Activities and Triggers

The business activity determines how the feature set is triggered:

| Business Activity Pattern | Triggered By |
|---------------------------|--------------|
| `operationId` (e.g., `listUsers`) | HTTP route match via OpenAPI contract |
| `{EventName} Handler` | Custom domain events |
| `{repository-name} Observer` | Repository changes |
| `File Event Handler` | File system events |
| `Socket Event Handler` | Socket events |

### Application Lifecycle

Special feature sets manage application lifecycle:

```aro
(* Entry point - exactly one per application *)
(Application-Start: My App) {
    Log "Starting application..." to the <console>.
    Start the <http-server> with <contract>.
    Return an <OK: status> for the <startup>.
}

(* Exit handler for graceful shutdown - optional *)
(Application-End: Success) {
    Log "Shutting down..." to the <console>.
    Stop the <http-server> with <application>.
    Return an <OK: status> for the <shutdown>.
}

(* Exit handler for errors - optional *)
(Application-End: Error) {
    Extract the <error> from the <shutdown: error>.
    Log "Error occurred" to the <console>.
    Return an <OK: status> for the <error-handling>.
}
```

---

## Literals

### String Literals

```ebnf
string_literal = '"' , { dq_string_char } , '"'
               | "'" , { sq_string_char } , "'" ;

dq_string_char = any_char - ('"' | "\\")          (* newlines are content *)
               | escape_sequence ;

sq_string_char = any_char - ("'" | "\\" | newline)
               | escape_sequence ;

escape_sequence = "\\" , ( "n" | "r" | "t" | "\\" | '"' | "'" | "0" )
                | "\\u{" , hex_digit , { hex_digit } , "}" ;
```

A double-quoted string may span multiple lines: a newline inside `"…"` is
content, exactly like any other character (GitLab #523). One delimiter
serves single-line and multiline strings alike, escape sequences and
`${…}` interpolation work across lines, and an unterminated string is
reported at its opening quote. Raw single-quoted strings remain
single-line.

```aro
Create the <letter> with "Dear guest,

Welcome to Brew & Bytes.".
```

Because every character between the quotes is kept, a multiline string is
written flush with the margin it should have in the output.

Triple-quoted strings (`"""…"""`) were **removed** in GitLab #524; the
lexer reports them with an error naming the replacement. They used to
strip the closing delimiter's indentation, so migrating one is a rewrite
rather than a change of delimiter: the text moves flush against the
margin it should print at.

**Examples:**
```
"hello world"
'single quotes also work'
"line one\nline two"
"line one
line two – written across source lines"
"unicode: \u{1F600}"
```

### Number Literals

```ebnf
number_literal  = integer_literal | float_literal ;

integer_literal = [ "-" ] , digit , { digit }
                | "0x" , hex_digit , { hex_digit }
                | "0b" , binary_digit , { binary_digit } ;

float_literal   = [ "-" ] , digit , { digit } , "." , digit , { digit } ,
                  [ exponent ] ;

exponent        = ( "e" | "E" ) , [ "+" | "-" ] , digit , { digit } ;
```

**Examples:**
```
42
-17
3.14159
2.5e10
0xFF
0b1010
```

### Boolean Literals

```ebnf
boolean_literal = "true" | "false" ;
```

### Null Literal

```ebnf
null_literal = "null" ;
```

### Array Literals

```ebnf
array_literal = "[" , [ expression , { "," , expression } ] , "]" ;
```

**Examples:**
```
[1, 2, 3]
["apple", "banana", "cherry"]
[]
```

### Object Literals

```ebnf
object_literal = "{" , [ entry , { "," , entry } ] , "}" ;
entry          = ( string_literal | identifier ) , ":" , expression ;
```

**Examples:**
```
{ name: "John", age: 30 }
{ "key-with-hyphen": true }
{}
```

### String Interpolation

Embed expressions within strings:

```ebnf
interpolated_string = '"' , { string_char | interpolation } , '"' ;
interpolation       = "${" , expression , "}" ;
```

**Examples:**
```
"Hello, ${<user>.name}!"
"Total: ${<count>} items"
"Result: ${<price> * <quantity>}"
```

---

## Expressions and Operators

### Primary Expressions

```ebnf
primary_expression = literal
                   | variable_reference
                   | grouped_expression
                   | array_literal
                   | object_literal ;

variable_reference = "<" , qualified_noun , ">" ;
grouped_expression = "(" , expression , ")" ;
```

A `variable_reference` operand carries the full `qualified_noun` form: a
qualified reference is a valid expression operand wherever a bare one is
(GitLab #496). Its semantics are identical to an Extract into a temporary —
the qualifier resolves as a field access (or registered qualifier) on the
base value before the surrounding expression uses it.

```aro
(* These two are equivalent: *)
Extract the <qty> from the <item: qty>.
Extract the <price> from the <item: price>.
Compute the <line-total> from <qty> * <price>.

Compute the <line-total> from <item: qty> * <item: price>.
```

### Member Access

```ebnf
member_expression = primary_expression , { member_access } ;
member_access     = "." , identifier
                  | "[" , expression , "]" ;
```

**Examples:**
```
<user>.name
<user>.address.city
<items>[0]
<map>["key"]
```

### Arithmetic Operators

```ebnf
arithmetic_op = "+" | "-" | "*" | "/" | "%" ;
```

| Operator | Description |
|----------|-------------|
| `+` | Addition |
| `-` | Subtraction |
| `*` | Multiplication; repetition when one operand is a String |
| `/` | Division |
| `%` | Modulo |

`+` is arithmetic only; text is joined with `++`.

**String repetition.** `*` with exactly one String operand repeats it:
`"●" * 7` and `7 * "●"` are both `"●●●●●●●"`, and a count of zero or less is
the empty string. The count must be an **Integer**. Any other count — a Float,
an exact amount, a Boolean — is a type mismatch, reported for the statement in
both `aro run` and `aro build`; it is never truncated to a count and never
multiplied as a number (GitLab #911). A String and a Float are an odd pair to
write on purpose: they usually arrive by accident, as a count read out of JSON,
and either guess would be wrong silently. Convert the count first
(`Transform the <times: int> from the <count>.`). Two String operands are not
repetition; numeric text multiplies as a number, as it does for `-` and `/`.

### Comparison Operators

```ebnf
comparison_op = "==" | "=" | "!=" | "is" | "is not"
              | "<" | ">" | "<=" | ">=" ;
```

`=` is a synonym for `==`, not an assignment: ARO has no assignment, so a
single `=` cannot be a typo *for* anything and reads unambiguously as
equality. It is the spelling `where` clauses use throughout `Examples/`
(`Filter the <errors> from <log-data> where <level> = "ERROR".`) and the one
the Language Guide uses for handler guards, and the parser has always accepted
both — this grammar simply did not say so (GitLab #678).

| Operator | Meaning |
|----------|---------|
| `==`, `=`, `is` | Equal |
| `!=`, `is not` | Not equal |
| `<` | Less than |
| `>` | Greater than |
| `<=` | Less than or equal |
| `>=` | Greater than or equal |

### Membership and Affix Operators

```ebnf
membership_op = "in" | "not" , "in" ;
affix_op      = "starts" , "with" | "ends" , "with" ;
```

| Operator | Meaning | Example |
|----------|---------|---------|
| `in` | Member of a collection or date range | `when <tag> in <allowed>` |
| `not in` | Not a member | `when <tag> not in <banned>` |
| `starts with` | Literal prefix | `when <path> starts with "/api"` |
| `ends with` | Literal suffix | `when <name> ends with ".aro"` |
| `contains` | Substring, or element of a collection | `when <name> contains "test"` |
| `matches` | Regular expression | `when <name> matches "^a.c"` |

These are the same operators ARO-0018 §2.1 specifies for `where`, and they mean
the same thing in both places — the two condition grammars had diverged, so a
predicate that filtered a collection could not guard a statement (GitLab #830).

`starts with` and `ends with` are **literal**, which is the point of having
them: `matches "^a.c"` accepts `axc` as readily as `a.c`, and every caller who
wanted a literal prefix had to remember to escape.

`starts` and `ends` are not reserved words. Only a following `with`, in
operator position, makes either one an operator — so `<starts>`, `<ends>` and
`<start-date>` stay available as names, for the reason GitLab #497 describes.
Likewise `not` alone remains the unary negation; only the pair `not in` is
infix.

### Logical Operators

```ebnf
logical_op = "and" | "or" | "not" ;
```

| Operator | Description |
|----------|-------------|
| `and` | Logical AND |
| `or` | Logical OR |
| `not` | Logical NOT |

The logical operators evaluate truthiness and yield a **boolean**. `or` is
therefore not a way to supply a fallback value: `<params: port> or 8080` is
`true`, not the port. Use `default` for that.

Because that misreading is common enough to have been taught by earlier
editions of the documentation, a **non-boolean literal under `and`/`or` is an
error** (GitLab #575). Such an operand has a truthiness fixed at parse time, so
it can only pin the result (`or 8080` is always true, `and 0` always false) or
contribute nothing — never anything a program wants. The diagnostic names
`default` and shows the rewrite. Boolean literals are left alone: `<x> or
false` is redundant but it is not a mistaken fallback, and generated source
writes it.

### The `default` Operator

```ebnf
default_expression = expression , "default" , expression ;
```

Yields the left operand when it is **present**, the right one otherwise:

```aro
Create the <port> with <params: port> default 8080.
Create the <host> with <params: host> default "0.0.0.0".
```

Present has exactly one meaning: the value exists. A missing variable, a
missing field on a record, and an explicit `nil`/`null` are absent; everything
else is present, **including `false`, `0`, `""` and `[]`** — those are values
the author wrote, and defaulting on falsiness rather than on absence is a
well-known source of bugs. Anything that is a genuine error (a type mismatch,
an out-of-bounds index) stays an error; `default` does not swallow it.

Defaults chain left-associatively, so the first present value wins:

```aro
Create the <region> with <params: region> default <config: region> default "eu".
```

`default` is contextual, not reserved: a variable or field may still be called
`default`. Inside a `where`-clause it keeps its query meaning as the fallback
for a lookup that found nothing (ARO-0018) — `Extract the <u> from the
<user-repository> where <id> is 99 default "nobody".` — because there it
follows the query, not an expression.

### String Concatenation

```ebnf
string_concat = "++" ;
```

### Operator Precedence

| Precedence | Operators | Associativity |
|------------|-----------|---------------|
| 1 (highest) | `.` `[]` | Left |
| 2 | unary `-` | Right |
| 3 | `*` `/` `%` | Left |
| 4 | `+` `-` `++` | Left |
| 5 | `default` | Left |
| 6 | `<` `>` `<=` `>=` | Left |
| 7 | `==` `!=` `is` `is not` `contains` `matches` | Left |
| 8 | `not` | Right |
| 9 | `and` | Left |
| 10 (lowest) | `or` | Left |

`default` sits between arithmetic and comparison so that both readings people
expect hold: `<a> default 1 + 2` defaults to three (the fallback is the whole
sum), and `<a> default 3 > 2` compares the defaulted value rather than
defaulting to a boolean.

This table is the whole story. **Grouping depends only on the operators, never
on the shape of the operands** — a rule that combines a comparison with a
named boolean fact groups the way it reads aloud:

```
<order-total> >= 50 or <prime-member>       (* (order-total >= 50) or prime-member *)
<age> >= 18 and <age> < 65                  (* (age >= 18) and (age < 65)           *)
<no-stock> or <qty> >= 10 and <express>     (* no-stock or ((qty >= 10) and express) *)
not <balance> >= 0                          (* not (balance >= 0)                    *)
```

Parentheses are for the reader, not for the parser. Writing
`(<order-total> >= 50) or <prime-member>` produces exactly the same tree as
leaving them out.

`not` deliberately sits *below* the comparisons rather than immediately above
them: `not <a> == <b>` negates the comparison. Unary `-` is the tight one, so
`-<a> * <b>` is `(-<a>) * <b>`.

Earlier implementations rewrote `and`/`or` whose left operand was a comparison
and whose right operand was a bare value, distributing the comparison's subject
across the connective — `<n> >= 15 or <vip>` became `<n> >= 15 or <n> >= <vip>`,
which failed with "Cannot convert Bool to number" (GitLab #520). No such
rewrite exists; a value list is written with `contains` or a repeated
comparison.

### Existence and Type Checks

```ebnf
existence_check = expression , "exists"
                | expression , "is" , "defined" ;

type_check = expression , "is" , [ "a" | "an" ] , type_name ;
type_name  = "String" | "Number" | "Boolean" | "List" | "Map" | identifier ;
```

**Examples:**
```
<user: email> exists
<optional-field> is defined
<value> is a Number
<items> is a List
```

### Pattern Matching

```ebnf
contains_check = expression , "contains" , expression ;
matches_check  = expression , "matches" , pattern ;
```

The `contains` operator (`<a> contains <b>`) dispatches on the runtime type of
the **left-hand operand** `a`:

| `a` (left)        | `b` (right) | Meaning                                        |
|-------------------|-------------|------------------------------------------------|
| list / collection | any         | element membership (`b` is an element of `a`)  |
| string            | string      | substring match (`b` occurs inside `a`)        |
| map / object      | string      | key membership (`a` has key `b`)               |
| any other type    | any         | `false`                                        |

This means `<clean-url> contains <base-domain>`, where both operands are
strings, performs a **substring** test — the natural reading — while
`<roles> contains "admin"` on a list still tests element membership. The
comparison is chosen by the left operand's runtime type; the lexer and parser
treat `contains` as a single operator regardless of operand types.

**Examples:**
```
<roles> contains "admin"              (* list membership  -> true if "admin" is an element of roles *)
<clean-url> contains <base-domain>    (* substring match  -> true if base-domain occurs in clean-url *)
<config> contains "timeout"           (* map key check    -> true if config has key "timeout"       *)
<email> matches ".*@company\\.com"
```

---

## Variable Scoping

### Scope Hierarchy

ARO has two scope levels:

```
+---------------------------------------------------------------+
|                        Global Scope                            |
|            (external dependencies, published variables)        |
|                                                                |
|  +---------------------------+  +---------------------------+  |
|  | Feature Set Scope         |  | Feature Set Scope         |  |
|  | (local variables)         |  | (local variables)         |  |
|  |                           |  |                           |  |
|  | - extracted values        |  | - extracted values        |  |
|  | - computed results        |  | - computed results        |  |
|  | - created objects         |  | - created objects         |  |
|  +---------------------------+  +---------------------------+  |
+---------------------------------------------------------------+
```

### Visibility Levels

| Visibility | Description | Accessible From |
|------------|-------------|-----------------|
| `internal` | Default, private to feature set | Same feature set only |
| `published` | Exported via `<Publish>` | Feature sets in same business activity |
| `external` | Provided by runtime/environment | Any feature set |

### Variable Definition

Variables are implicitly defined by ARO statements. The **result** of an action creates a new variable:

```aro
Extract the <user> from the <request>.
           ^^^^
           Creates variable "user" with visibility "internal"
```

**Rules:**
1. The result of an ARO statement creates a new variable
2. The variable is bound to the value produced by the action
3. Default visibility is `internal`
4. Variables are **immutable** - once bound, they cannot be rebound

### Definition Semantics by Action Type

| Action Type | Result Variable | Object Variable |
|-------------|-----------------|-----------------|
| Request | Creates new | Must exist (external or internal) |
| Own | Creates new | Must exist (internal) |
| Response | - (no variable) | Must exist |
| Export | Creates alias | Must exist |

### Publishing Variables

The Publish statement exports a variable for other feature sets:

```ebnf
publish_statement = "<Publish>" , "as" , "<" , external_name , ">" ,
                    "<" , internal_variable , ">" ,
                    [ "when" , expression ] , "." ;
```

**Syntax:**
```aro
Publish as <external-name> <internal-variable>.
Publish as <external-name> <internal-variable> when <condition>.
```

**Example:**
```aro
Publish as <authenticated-user> <user>.
Publish as <headline-score> <score> when <score> > 50.
```

**Semantics:**
1. `internal-variable` must be defined in the current feature set
2. `external-name` becomes accessible to feature sets in the same business activity
3. Both names can be used (alias created)
4. With a `when` guard, a false condition skips the publish entirely — the
   external name stays **unpublished** rather than published with a placeholder,
   so a reader fails the way an absent binding always fails

Publishing is an effect, and the guard is the same clause every action statement
takes. Without it the condition had to move to every reader, which is both the
wrong place and once per reader (GitLab #830).

### Cross-Feature-Set Access

Published variables are only accessible within the **same business activity**:

```aro
(* Both feature sets share "User Management" business activity *)

(Authentication: User Management) {
    Extract the <user> from the <request>.
    Publish as <authenticated-user> <user>.
}

(Profile Service: User Management) {
    (* Can access - same business activity *)
    Retrieve the <profile> for the <authenticated-user>.
}

(Order Processing: Commerce) {
    (* ERROR - different business activity *)
    Retrieve the <orders> for the <authenticated-user>.
}
```

### Framework-Provided Variables

Some variables are provided by the runtime:

| Variable | Description |
|----------|-------------|
| `<request>` | Incoming HTTP request |
| `<context>` | Execution context |
| `<pathParameters>` | URL path parameters |
| `<environment>` | Environment variables |

---

## Variable Immutability

### Overview

Variables in ARO are **immutable**. Once bound, they cannot be rebound to a different value.

**Rationale:**
- Makes data flow explicit and traceable
- Prevents accidental mutation bugs
- Enables functional programming patterns
- Simplifies reasoning about program behavior

### Enforcement

**Compile-time**: The semantic analyzer detects duplicate bindings and reports an error:

```
error: Cannot rebind variable 'value' - variables are immutable
  at line 4, column 13

  Variable 'value' was already defined at line 1, column 13

  Hint: Create a new variable with a different name instead
  Example: Create the <value-updated> with "second"
```

**Runtime**: A safety check refuses the rebind — the existing value stays bound —
and the statement that attempted it fails with a runtime error (GitLab #495).
Per ARO-0006, the error is a message the process survives to deliver: a REPL or
notebook session reports the failing cell and keeps running, and a server keeps
serving. The check is reachable whenever the analyzer could not see the earlier
binding — a REPL cell rebinding a previous cell's variable (each cell is its own
program), a binding made inside a nested scope such as a match arm, or a bind
performed by a plugin:

```
Runtime Error: Cannot rebind immutable variable 'value'

Variables in ARO are immutable. Once bound, they cannot be changed.
Create a new variable instead: <Action> the <value-updated> ...

This error indicates the semantic analyzer missed a duplicate binding.
Please report this as a compiler bug.
```

### Creating Transformed Values

To transform existing values, create new variables with descriptive names:

```aro
(* ❌ Invalid - attempts to rebind *)
Create the <value> with 10.
Compute the <value> from <value> + 5.  (* Error: Cannot rebind 'value' *)

(* ✅ Valid - creates new variables *)
Create the <value> with 10.
Compute the <value-incremented> from <value> + 5.
Compute the <value-doubled> from <value-incremented> * 2.
```

Variable names should reflect their state in the transformation pipeline:
- `value` → `value-incremented` → `value-doubled`

### Loop Variables

Loop variables are immutable **per iteration**. Each iteration creates fresh bindings in a child execution context:

```aro
for each <item> in <items> {
    (* ❌ Cannot rebind loop variable within iteration *)
    Compute the <item> from <item> + 1.  (* Error *)

    (* ✅ Create new variable from loop variable *)
    Compute the <item-incremented> from <item> + 1.
}
```

**Implementation**: Loop execution creates a child `RuntimeContext` for each iteration, providing fresh variable bindings.

### Framework Variables

Variables with `_` prefix are framework-internal and exempt from immutability checks:

```aro
(* Framework variables can be rebound *)
Create the <_internal> with "first".
Create the <_internal> with "second".  (* Allowed *)
```

**User code should not use `_` prefixed names.**

---

## Qualifier-as-Name Syntax

For computed values, the qualifier determines the operation while the base becomes the variable name:

### Syntax Pattern

```
<variable-name: operation>
     ^              ^
     |              |
     |              +-- Selects what computation to perform
     +-- Name of the resulting variable
```

### Motivation

Without this feature, computing multiple values of the same type overwrites previous results:

```aro
(* Problem: Both bind to 'length', second overwrites first *)
Compute the <length> from the <first-message>.
Compute the <length> from the <second-message>.  (* overwrites! *)
```

### Solution

Use the qualifier to specify the operation:

```aro
(* Solution: Distinct variable names, same operation *)
Compute the <first-len: length> from the <first-message>.
Compute the <second-len: length> from the <second-message>.

(* Both values available for comparison *)
Compare the <same-length> from the <first-len> against the <second-len>.
```

### Backward Compatibility

Legacy syntax continues to work when the base identifier matches a known operation:

```aro
(* Legacy syntax: 'length' is both variable name AND operation *)
Compute the <length> from the <message>.

(* New syntax: variable name and operation are separate *)
Compute the <msg-length: length> from the <message>.
```

### Supported Operations

| Action | Operations |
|--------|------------|
| Compute | `hash` (SHA256 - for checksums/data integrity only), `length`, `count`, `uppercase`, `lowercase` |
| Validate | `required`, `exists`, `nonempty`, `email`, `numeric` |
| Transform | `string`, `int`, `double`, `bool`, `json` |
| Sort | `ascending`, `descending` |

### Examples

| Statement | Variable | Operation |
|-----------|----------|-----------|
| `Compute the <msg-len: length> from <msg>.` | msg-len | length |
| `Compute the <length> from <msg>.` | length | length |
| `Compute the <upper-name: uppercase> from <name>.` | upper-name | uppercase |
| `Validate the <email-valid: email> for <input>.` | email-valid | email |

### Security Note: Hash Operation

⚠️ **WARNING**: The `hash` operation uses SHA256, which is suitable for:
- ✅ Checksums and data integrity verification
- ✅ Deterministic content hashing
- ✅ Non-security-critical hashing

**NOT suitable for:**
- ❌ Password storage (use PBKDF2, bcrypt, or Argon2 instead)
- ❌ Cryptographic signatures (use HMAC or digital signatures)

SHA256 without salt and key stretching is vulnerable to rainbow table and brute force attacks when used for passwords.

---

## Complete Example

```aro
(*
 * File Integrity Verification Example
 * Demonstrates core ARO syntax and features
 *)

(File Integrity Verification: Security) {
    // Extract file content and expected checksum from request
    Extract the <content> from the <request: body content>.
    Extract the <expected-checksum> from the <request: body checksum>.

    // Compute file checksum for integrity verification
    Compute the <actual-checksum: hash> from the <content>.

    // Compare checksums
    Compare the <checksum-match> from the <actual-checksum> against the <expected-checksum>.

    // Validate and respond
    Validate the <integrity> for the <comparison>.
    Return an <OK: status> for the <integrity>.

    // Publish verification result for other feature sets
    Publish as <verified-content> <content>.
}

(Content Processing: Security) {
    // Access published variable from same business activity
    Transform the <processed-data: uppercase> from the <verified-content>.
    Return an <OK: status> with <processed-data>.
}

(Audit Logging: Security) {
    Log "File integrity verified" to the <console>.
    Store the <audit-record> into the <audit-repository>.
}
```

---

## Formal Grammar

```ebnf
(* ===========================================
   ARO Language Fundamentals Grammar
   =========================================== *)

(* Program Structure *)
program             = { feature_set } ;

feature_set         = "(" , identifier_sequence , ":" , identifier_sequence , ")" ,
                      "{" , { statement } , "}" ;

identifier_sequence = identifier , { identifier } ;

(* Statements *)
statement           = aro_statement
                    | publish_statement ;

(* ARO Statement *)
aro_statement       = action_clause , result_clause , object_clause , "." ;

action_clause       = "<" , identifier , ">" ;

result_clause       = [ article ] , "<" , qualified_noun , ">" ;

object_clause       = preposition , [ article ] , "<" , qualified_noun , ">"
                    | "to" , [ article ] , "<" , qualified_noun , ">" ;

(* Qualified Noun *)
qualified_noun      = compound_identifier , [ ":" , specifier_list ] ;

specifier_list      = compound_identifier , { compound_identifier } ;

(* Publish Statement *)
publish_statement   = "<" , "Publish" , ">" , "as" ,
                      "<" , compound_identifier , ">" ,
                      "<" , compound_identifier , ">" , "." ;

(* Literals *)
literal             = string_literal
                    | number_literal
                    | boolean_literal
                    | null_literal
                    | array_literal
                    | object_literal ;

string_literal      = '"' , { string_content } , '"' ;
string_content      = string_char | interpolation ;
interpolation       = "${" , expression , "}" ;

number_literal      = integer | float ;
integer             = [ "-" ] , digit , { digit } ;
float               = [ "-" ] , digit , { digit } , "." , digit , { digit } ;

boolean_literal     = "true" | "false" ;
null_literal        = "null" ;

array_literal       = "[" , [ expr_list ] , "]" ;
object_literal      = "{" , [ entry_list ] , "}" ;
expr_list           = expression , { "," , expression } ;
entry_list          = entry , { "," , entry } ;
entry               = ( string_literal | identifier ) , ":" , expression ;

(* Expressions *)
expression          = logical_or ;
logical_or          = logical_and , { "or" , logical_and } ;
logical_and         = logical_not , { "and" , logical_not } ;
logical_not         = [ "not" ] , comparison ;
comparison          = additive , [ comp_op , additive ] ;
additive            = multiplicative , { add_op , multiplicative } ;
multiplicative      = unary , { mult_op , unary } ;
unary               = [ "-" | "not" ] , postfix ;
postfix             = primary , { "." , identifier | "[" , expression , "]" } ;
primary             = literal
                    | variable_ref
                    | "(" , expression , ")" ;

variable_ref        = "<" , qualified_noun , ">" ;

comp_op             = "==" | "!=" | "<" | ">" | "<=" | ">="
                    | "is" | "is" , "not" ;
add_op              = "+" | "-" | "++" ;
mult_op             = "*" | "/" | "%" ;

(* Lexical Elements *)
compound_identifier = identifier , { "-" , identifier } ;
identifier          = letter , { alphanumeric } ;
article             = "a" | "an" | "the" ;
preposition         = "from" | "for" | "against" | "to"
                    | "into" | "via" | "with" | "on" | "at" | "by" ;

(* Character Classes *)
letter              = "A" ... "Z" | "a" ... "z" ;
digit               = "0" ... "9" ;
alphanumeric        = letter | digit ;

(* Comments *)
block_comment       = "(*" , { any_character } , "*)" ;
line_comment        = "//" , { any_character - newline } , newline ;
```

---

## Semantic Summary

| Construct | Creates Variable | Consumes Variable | Visibility |
|-----------|------------------|-------------------|------------|
| ARO (Request) | result | object | internal |
| ARO (Own) | result | object | internal |
| ARO (Response) | - | result, object | - |
| Publish | external_name | internal_variable | published |

### Data Flow

```
            +-------------+
  External  |   REQUEST   |  Internal
   Input -->|   Actions   |-->  Variables
            +-------------+
                  |
                  v
            +-------------+
  Internal  |     OWN     |  Internal
 Variables->|   Actions   |->  Variables
            +-------------+
                  |
                  v
            +-------------+
  Internal  |  RESPONSE   |  External
 Variables->|   Actions   |-->  Output
            +-------------+
```
