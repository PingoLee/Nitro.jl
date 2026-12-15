MIT License

Copyright (c) 2022 Nathan Ortega (Original Oxygen.jl code)
Copyright (c) 2026 Nitro.jl Contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.


Portions of `src/utilities/multipart.jl` (the multipart/form-data parser), of
`src/utilities/sniff.jl` (the content-sniffing table and its JSON detection), of
`src/routetree.jl` (the route tree's matching rules), of `src/utilities/http1parser.jl` (the
HTTP/1.1 request parser's checks), of `src/core/h1conn.jl`, `src/core/h1write.jl` and
`src/core/h1server.jl` (the HTTP/1.1 connection loop's deadlines, error answers and drain, and the
response head's framing rules and status texts), of `src/response.jl` (the seekable file body), of `src/core/filebody.jl` (serving a file's content: the preconditions, the ETag scan, the HTTP-date parse, the content type,
and its range selection), of `src/websockets.jl` and `src/core/transport.jl` (the WebSocket frame
codec, read task and message API, the server handshake, and the WebSocket Origin rule with the URL
parsing it needs), of `test/multipart_parser_tests.jl` and of
`test/.helpers/http1/verdict.jl` (the header-joining rule the conformance verdict applies) are
ported from HTTP.jl, as are the Server-Sent Events frame and its checks in `src/response.jl`.
HTTP.jl is licensed under the MIT "Expat" License:

> Copyright (c) 2026: https://github.com/JuliaWeb/HTTP.jl/graphs/contributors.
>
> Permission is hereby granted, free of charge, to any person obtaining a copy
> of this software and associated documentation files (the "Software"), to deal
> in the Software without restriction, including without limitation the rights
> to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
> copies of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all
> copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
> IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
> FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
> LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.

`test/.helpers/http1/corpus_llhttp.jl` is converted from nodejs/llhttp's request test vectors
(`test/request/*.md`, https://github.com/nodejs/llhttp), which are licensed under the MIT License:

> Copyright © 2018 Fedor Indutny
>
> Permission is hereby granted, free of charge, to any person obtaining a
> copy of this software and associated documentation files (the
> "Software"), to deal in the Software without restriction, including
> without limitation the rights to use, copy, modify, merge, publish,
> distribute, sublicense, and/or sell copies of the Software, and to permit
> persons to whom the Software is furnished to do so, subject to the
> following conditions:
>
> The above copyright notice and this permission notice shall be included
> in all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
> OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
> MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
> NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
> DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
> OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
> USE OR OTHER DEALINGS IN THE SOFTWARE.
