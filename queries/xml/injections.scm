; inherits: xml

; MyBatis Mapper SQL statements and dynamic SQL blocks
((element
  (STag
    (Name) @_name)
  (content) @injection.content)
  (#any-of? @_name
    "select" "insert" "update" "delete" "sql"
    "if" "where" "set" "foreach" "when" "otherwise" "trim")
  (#set! injection.language "sql"))
