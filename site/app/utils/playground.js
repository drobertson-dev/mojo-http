export const examples = {
  hello: {
    title: 'Hello',
    label: 'Path parameter',
    url: '/_demo/hello/Mojo',
    sample: 'Hello, Mojo!',
    description: 'The router takes the name from the path and passes it to the handler.',
    docs: ['Routing', '/docs/getting-started#define-the-routes'],
  },
  scores: {
    title: 'Dictionary',
    label: 'Typed JSON',
    url: '/_demo/scores',
    sample: '{"scores":{"Ada":42,"Lin":17}}',
    description:
      'Update a dictionary directly, then encode the model as JSON. This example uses the unreleased version on main.',
    docs: ['Dictionaries', '/docs/api#dictionaries'],
  },
  ticks: {
    title: 'Stream',
    label: 'Two requests',
    url: '/_demo/ticks',
    sample: 'tick 0\ntick 1\ntick 2\ntick 3\ntick 4',
    description:
      'One worker sends five lines, 200 ms apart, and returns after tick 4. The same worker can answer a greeting while the stream waits.',
    docs: ['How scheduling works', '/docs/architecture#the-runtime'],
  },
}
