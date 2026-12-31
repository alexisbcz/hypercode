// Written for Hypercode. Stands in for native modules that nothing in a local extension host on macOS or Linux reaches.
throw Object.assign(new Error('This module is not part of the extension host of Hypercode'), { code: 'MODULE_NOT_FOUND' });
