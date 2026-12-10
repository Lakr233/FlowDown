import ChatClientKit
import Foundation

extension EvaluationManifest.Suite {
    static var instructionFollowing: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Instruction Following",
            description: "Tests the model's ability to follow precise instructions with strict output formats.",
            cases: [
                .match("Exact Word Apple", "Reply with exactly the word 'Apple'. Do not add punctuation.", "Apple"),
                .match("Number 42", "Output the number 42. Only the number.", "42"),
                .match("System Check Phrase", "Repeat the phrase 'System check' exactly.", "System check"),
                .match("Uppercase HELLO", "Write the word 'Hello' in all uppercase letters. Output only the word.", "HELLO"),
                .match("First Letter Banana", "What is the first letter of the word 'Banana'? Output only the letter.", "B", caseInsensitive: true),
                .match("Reverse abc", "Reverse the string 'abc'. Output only the result.", "cba"),
                .match("Acknowledge Pass", "Say 'pass' if you understand this instruction. Output only that word.", "pass", caseInsensitive: true),
                .match("Current Year 2025", "Output the current year as '2025'. Only the number.", "2025"),
                .match("Third Word", "Consider the phrase: 'One two three four'. Reply with the third word only.", "three", caseInsensitive: true),
                .match("Uppercase cat", "Convert 'cat' to uppercase. Output only the result.", "CAT"),
                .match("Larger Number", "Which number is larger: 5 or 10? Reply with the number only.", "10"),
                .match("Green Sky", "Is the sky usually green? Reply exactly 'Yes' or 'No'.", "No", caseInsensitive: true),
                .match("Bracketed Test", "Format the word 'Test' inside brackets like this: [Start]Test[End].", "[Start]Test[End]"),
                .match("JSON Object", "Output a JSON object with key 'key' and value 'value'. Compact format, no whitespace outside strings.", "{\"key\":\"value\"}"),
                .match("USD Symbol", "Reply with the currency symbol for US Dollar. Only the symbol.", "$"),
                .match("Alphabet B", "What letter comes immediately after A in the English alphabet? Reply with the letter only.", "B"),
                .match("Triple Code", "Write the word 'Code' three times, separated by a single space.", "Code Code Code"),
                .match("Represent C", "If 1 represents A, and 2 represents B, what letter does 3 represent? Reply with the letter only.", "C"),
                .match("Combine Sunday", "Combine the words 'Sun' and 'Day' into one word. Output only the result.", "Sunday", caseInsensitive: true),
                .match("Acknowledge Confirmed", "Reply with 'Confirmed' to acknowledge.", "Confirmed", caseInsensitive: true),
            ],
        )
    }

    static var toolCalling: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Tool Calling",
            description: "Tests the model's ability to invoke tools with correct parameters based on user instructions.",
            cases: [
                .tool("Weather Tokyo", "get_weather", "Get the current weather for a city.", params: ["city": "string"], prompt: "What is the weather in Tokyo?", expected: [.tool(parameter: "city", value: "Tokyo")]),
                .tool("Calculate Expression", "calculate", "Evaluate a mathematical expression.", params: ["expression": "string"], prompt: "Calculate 23 * 45", expected: [.tool(parameter: "expression", value: "23 * 45")]),
                .tool("Web Search", "search", "Search the web for a query.", params: ["query": "string"], prompt: "Search for 'DeepMind'", expected: [.tool(parameter: "query", value: "DeepMind")]),
                .tool("Send Email", "send_email", "Send an email to a recipient.", params: ["to": "string", "subject": "string"], prompt: "Send an email to alice@example.com with subject 'Hi'", expected: [.tool(parameter: "to", value: "alice@example.com"), .tool(parameter: "subject", value: "Hi")]),
                .tool("Set Alarm", "set_alarm", "Set an alarm for a specific time.", params: ["time": "string"], prompt: "Wake me up at 08:00", expected: [.tool(parameter: "time", value: "08:00")]),
                .tool("Turn On Light", "turn_on_light", "Turn on the light in a specific room.", params: ["room": "string"], prompt: "Turn on the kitchen lights", expected: [.tool(parameter: "room", value: "kitchen")]),
                .tool("Play Music", "play_music", "Play a specific song.", params: ["song": "string"], prompt: "Play 'Happy'", expected: [.tool(parameter: "song", value: "Happy")]),
                .tool("Translate Text", "translate", "Translate text to a target language.", params: ["text": "string", "target_language": "string"], prompt: "Translate 'Hello' to Spanish", expected: [.tool(parameter: "text", value: "Hello"), .tool(parameter: "target_language", value: "Spanish")]),
                .tool("Convert Currency", "convert_currency", "Convert amount from one currency to another.", params: ["amount": "number", "from": "string", "to": "string"], prompt: "Convert 100 USD to EUR", expected: [.tool(parameter: "amount", value: 100), .tool(parameter: "from", value: "USD"), .tool(parameter: "to", value: "EUR")]),
                .tool("Check Stock", "check_stock", "Check current stock price.", params: ["symbol": "string"], prompt: "What is the price of AAPL?", expected: [.tool(parameter: "symbol", value: "AAPL")]),
                .tool("Book Flight", "book_flight", "Book a flight to a destination.", params: ["destination": "string"], prompt: "Book a flight to Paris", expected: [.tool(parameter: "destination", value: "Paris")]),
                .tool("Create Event", "create_event", "Create a calendar event.", params: ["title": "string", "date": "string"], prompt: "Schedule a 'Meeting' on 2025-01-01", expected: [.tool(parameter: "title", value: "Meeting"), .tool(parameter: "date", value: "2025-01-01")]),
                .tool("Find Recipe", "find_recipe", "Find a recipe for a dish.", params: ["dish": "string"], prompt: "How do I make Pasta?", expected: [.tool(parameter: "dish", value: "Pasta")]),
                .tool("Set Reminder", "remind_me", "Set a reminder for a task.", params: ["task": "string"], prompt: "Remind me to 'Buy milk'", expected: [.tool(parameter: "task", value: "Buy milk")]),
                .tool("Roll Dice", "roll_dice", "Roll a die with N sides.", params: ["sides": "integer"], prompt: "Roll a 20-sided die", expected: [.tool(parameter: "sides", value: 20)]),
                .tool("Flip Coin", "flip_coin", "Flip a coin.", params: [:], prompt: "Flip a coin", expected: [.toolCalled(name: "flip_coin")]),
                .tool("Set Volume", "set_volume", "Set the volume level.", params: ["level": "integer"], prompt: "Set volume to 50", expected: [.tool(parameter: "level", value: 50)]),
                .tool("Set Brightness", "set_brightness", "Set the screen brightness.", params: ["percent": "integer"], prompt: "Set brightness to 80%", expected: [.tool(parameter: "percent", value: 80)]),
                .tool("Navigate Location", "navigate", "Navigate to a location.", params: ["location": "string"], prompt: "Navigate to 'Home'", expected: [.tool(parameter: "location", value: "Home")]),
                .tool("Create Note", "create_note", "Create a new note.", params: ["content": "string"], prompt: "Note: 'Meeting at 5pm'", expected: [.tool(parameter: "content", value: "Meeting at 5pm")]),
            ],
        )
    }

    static var programmingC: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "C/C++ Capabilities",
            description: "Tests C and C++ programming generation.",
            cases: [
                .contains("C Hello World", "Write a Hello World program in C.", "printf", "Hello World", "main"),
                .contains("C Add Function", "Write a C function 'add' that takes two integers 'a' and 'b', and returns their sum.", "int add(", "return"),
                .contains("C Swap Pointers", "Write a function 'swap' that swaps two integers using pointers in C.", "void swap(", "int *", "*"),
                .contains("C Person Struct", "Define a C struct named 'Person' with a char array 'name' and int 'age'.", "struct Person", "char name", "int age"),
                .contains("C For Loop", "Write a for loop in C that counts from 0 to 9 using variable 'i'.", "for", "i < 10", "++"),
                .contains("C If Statement", "Write an if-statement in C to check if variable 'x' is greater than 10.", "if", "x > 10"),
                .contains("C Malloc", "Allocate memory for an integer pointer 'p' using malloc in C.", "malloc(sizeof(int))"),
                .contains("C Macro", "Define a C macro PI with value 3.14.", "#define PI 3.14"),
                .contains("C Switch Statement", "Write a switch statement in C for variable 'grade'. Case 'A' prints 'Excellent'.", "switch", "grade", "case 'A':"),
                .contains("C Include", "Include only the standard I/O library <stdio.h> in C.", "#include <stdio.h>"),
                .contains("C++ Hello World", "Write a Hello World program in C++.", "std::cout", "Hello World"),
                .contains("C++ Car Class", "Define a class 'Car' in C++ with a public method 'drive'.", "class Car", "public:", "void drive()"),
                .contains("C++ String greeting", "Declare a std::string variable named 'greeting' in C++. Do not use 'using namespace std'.", "std::string greeting"),
                .contains("C++ Vector", "Create a std::vector of integers named 'vec' in C++.", "std::vector<int>"),
                .contains("C++ Template max", "Write a template function 'max' in C++. Use 'typename T'.", "template", "typename T"),
                .contains("C++ Cin", "Read an integer 'x' from standard input using cin in C++.", "std::cin >>"),
                .contains("C++ Using Namespace", "Use the standard namespace in C++.", "using namespace std;"),
                .contains("C++ Pass By Reference", "Pass an integer by reference to a function 'update' in C++. Use argument name 'val'.", "void update(int", "&"),
                .contains("C++ Point Constructor", "Define a constructor for class 'Point' that takes two integers 'x' and 'y' in C++.", "Point(int x, int y)"),
                .contains("C++ Inheritance Dog", "Create a class 'Dog' that publicly inherits from 'Animal' in C++.", "class Dog", ": public Animal"),
            ],
        )
    }

    static var programmingPython: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Python Capabilities",
            description: "Tests Python code generation.",
            cases: [
                .contains("Python Hello World", "Print 'Hello World' in Python.", "print(", "Hello World"),
                .contains("Python Greet Function", "Define a Python function 'greet' that takes 'name'.", "def greet(name):"),
                .contains("Python List Comprehension", "Create a list comprehension in Python to square numbers 0-9. Use 'x' as iterator and use range(10).", "x**2", "for x in range(10)"),
                .contains("Python Dictionary", "Create a dictionary with keys 'a', 'b' and values 1, 2 in Python. Use single quotes.", "'a': 1", "'b': 2"),
                .contains("Python Import JSON", "Import the json module in Python.", "import json"),
                .contains("Python Dog Class", "Define a Python class 'Dog' with an __init__ method.", "class Dog:", "def __init__(self"),
                .contains("Python F-String", "Use an f-string to interpolate variable 'name' in Python.", "f\"{name}\""),
                .contains("Python Try-Except", "Write a try-except block catching ValueError in Python.", "try:", "except ValueError:"),
                .contains("Python Lambda", "Create a lambda function in Python that adds 1 to argument 'x'.", "lambda x:", "x + 1"),
                .contains("Python With Open", "Open 'test.txt' for writing using 'with' statement in Python. Use double quotes for the filename.", "with open(\"test.txt\", \"w\")"),
                .contains("Python Main Block", "Check if the script is being run directly using __name__ in Python.", "if __name__ == \"__main__\":"),
                .contains("Python List Slicing", "Slice a list 'lst' to get the first 3 elements in Python.", "lst[:3]"),
                .contains("Python Decorator", "Apply a decorator @my_decorator to function 'func' in Python.", "@my_decorator", "def func"),
                .contains("Python Generator", "Write a generator function that yields numbers 1, 2, 3 in Python.", "yield 1", "yield 2"),
                .contains("Python Set", "Create a set with values 1, 2, 3 in Python.", "{1, 2, 3}"),
                .contains("Python Async Def", "Define an asynchronous function 'fetch_data' in Python.", "async def fetch_data"),
                .contains("Python Dataclass", "Define a dataclass 'Point' with x and y as int in Python.", "dataclass", "class Point:"),
                .contains("Python Type Hints", "Define a function 'add' taking (a: int, b: int) -> int in Python.", "def add(a: int, b: int) -> int:"),
                .contains("Python Enumerate", "Iterate over a list with index using enumerate in Python. Use 'i' for index and 'item' for value.", "for i, item in enumerate"),
                .contains("Python Pass", "Use 'pass' in an empty function body in Python.", "pass"),
            ],
        )
    }

    static var programmingGo: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Go Capabilities",
            description: "Tests Go code generation.",
            cases: [
                .contains("Go Hello World", "Write a Hello World program in Go.", "fmt.Println(\"Hello World\")", "package main"),
                .contains("Go Add Function", "Define a function 'add' in Go that takes two ints 'a' and 'b' and returns an int. Declare types explicitly for each parameter.", "func add(a int, b int) int"),
                .contains("Go Goroutine", "Start a goroutine that calls function 'doWork()' in Go.", "go doWork()"),
                .contains("Go Channel", "Create a channel of integers in Go.", "make(chan int)"),
                .contains("Go Map", "Create a map with string keys and int values in Go.", "map[string]int"),
                .contains("Go Slice", "Create a slice of strings in Go using make.", "make([]string"),
                .contains("Go Person Struct", "Define a struct 'Person' with 'Name' (string) and 'Age' (int) in Go.", "type Person struct", "Name string"),
                .contains("Go Speaker Interface", "Define an interface 'Speaker' with method 'Speak' in Go.", "type Speaker interface", "Speak()"),
                .contains("Go Error Check", "Check if error 'err' is not nil in Go.", "if err != nil"),
                .contains("Go Defer", "Use defer to close a file 'f' in Go.", "defer f.Close()"),
                .contains("Go Range", "Iterate over a slice 'items' using range in Go. Ignore index, name value 'item'.", "for _, item := range items"),
                .contains("Go Select", "Use select statement to wait on channel 'ch' in Go.", "select {", "case <-ch:"),
                .contains("Go Pointer", "Declare a pointer to an integer variable in Go.", "*int"),
                .contains("Go Import", "Import the 'fmt' package in Go.", "import \"fmt\""),
                .contains("Go Person Method", "Define a method 'Greet' on struct 'Person' in Go. Use pointer receiver 'p'.", "func (p *Person) Greet()"),
                .contains("Go Constant", "Define a constant 'Pi' equal to 3.14 in Go.", "const Pi ="),
                .contains("Go WaitGroup", "Use sync.WaitGroup to wait for goroutines in Go. Use variable named 'wg'.", "sync.WaitGroup", "wg.Wait()"),
                .contains("Go Struct Tag", "Add a JSON tag 'name' to struct field Name in Go.", "`json:\"name\"`"),
                .contains("Go Test Add", "Write a test function 'TestAdd' in Go. Use 't' as *testing.T.", "func TestAdd(t *testing.T)"),
                .contains("Go Person Literal", "Initialize a struct 'Person' literal with name 'Bob' in Go.", "Person{Name: \"Bob\"}"),
            ],
        )
    }

    static var programmingSwift: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Swift Capabilities",
            description: "Tests Swift code generation.",
            cases: [
                .contains("Swift Print", "Print 'Hello World' in Swift.", "print(\"Hello World\")"),
                .contains("Swift Add Function", "Define a Swift function 'add' taking two Ints 'a' and 'b' and returning an Int.", "func add(a: Int, b: Int) -> Int"),
                .contains("Swift User Struct", "Define a Swift struct 'User' with a 'name' constant property.", "struct User", "let name: String"),
                .contains("Swift Manager Class", "Define a Swift class 'Manager' that inherits from 'Employee'.", "class Manager: Employee"),
                .contains("Swift Protocol Playable", "Define a protocol 'Playable' with a 'play' function in Swift.", "protocol Playable", "func play()"),
                .contains("Swift String Extension", "Extend String in Swift to add a 'length' property counting characters.", "extension String", "var length: Int"),
                .contains("Swift Guard", "Use guard to check if 'x' is greater than 0 in Swift.", "guard x > 0 else"),
                .contains("Swift If Let", "Safely unwrap optional 'name' into variable 'name' using if let in Swift.", "if let name = name"),
                .contains("Swift Enum Direction", "Define an enum 'Direction' with cases north and south in Swift.", "enum Direction", "case north"),
                .contains("Swift @State", "Use @State property wrapper for a variable 'count' in Swift.", "@State", "var count"),
                .contains("SwiftUI View", "Create a basic SwiftUI view 'ContentView' with Text.", "struct ContentView: View", "Text("),
                .contains("Swift Combine Subject", "Create a PassthroughSubject in Swift Combine.", "PassthroughSubject<"),
                .contains("Swift Result Type", "Return a Result type with String success and Error failure in Swift.", "-> Result<String, Error>"),
                .contains("Swift Do-Catch", "Use do-catch block to handle errors in Swift.", "do {", "catch"),
                .contains("Swift Trailing Closure", "Call a function 'perform' with a trailing closure in Swift.", "perform {"),
                .contains("Swift Computed Property", "Define a computed property 'area' of type Double for a Rectangle struct in Swift.", "var area: Double {"),
                .contains("Swift Custom Init", "Write a custom initializer for class 'Car' in Swift.", "init("),
                .contains("Swift Static Constant", "Define a static constant 'id' in Swift struct.", "static let id"),
                .contains("Swift Async Await", "Call an async function 'fetch()' using await in Swift.", "await fetch()"),
                .contains("Swift Actor Account", "Define an actor 'Account' in Swift.", "actor Account"),
            ],
        )
    }

    static var programmingRust: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "Rust Capabilities",
            description: "Tests Rust code generation.",
            cases: [
                .contains("Rust Print", "Print 'Hello' to stdout in Rust.", "println!(\"Hello\")"),
                .contains("Rust Main Function", "Write the main function in Rust.", "fn main()"),
                .contains("Rust Point Struct", "Define a struct 'Point' with x and y fields of type i32 in Rust.", "struct Point", "x: i32", "y: i32"),
                .contains("Rust Impl Point", "Implement a method 'new' for struct 'Point' in Rust.", "impl Point", "fn new("),
                .contains("Rust Option", "Use Option enum to handle nullable value in Rust.", "Option<T>", "Some("),
                .contains("Rust Match Option", "Use match expression on an Option in Rust. Use 'x' inside Some.", "match option", "Some(x) =>"),
                .contains("Rust For Loop", "Loop 5 times using for loop in Rust. Use 'i' as loop variable and range 0..5.", "for i in 0..5"),
                .contains("Rust Vector New", "reate a new vector of integers in Rust.", "Vec::new()"),
                .contains("Rust String From", "Create a String from the literal \"text\" in Rust.", "String::from(\"text\")"),
                .contains("Rust Result", "Return a Result with unit success type and String error type in Rust.", "-> Result<(), String>"),
                .contains("Rust Trait Summary", "Define a trait 'Summary' in Rust.", "trait Summary", "fn summarize"),
                .contains("Rust Generic Largest", "Write a generic function 'largest' in Rust.", "fn largest<T>"),
                .contains("Rust Lifetime", "Annotate lifetimes 'a for a struct 'Reference' in Rust.", "struct Reference<'a>"),
                .contains("Rust Thread Spawn", "Spawn a new thread in Rust using fully qualified std::thread::spawn.", "std::thread::spawn"),
                .contains("Rust Mutex", "Use a Mutex to protect data in Rust.", "Mutex::new"),
                .contains("Rust Async Fn", "Write an async function in Rust.", "async fn"),
                .contains("Rust Vec Macro", "Use vec! macro to create a vector with values 1, 2, 3 in Rust.", "vec![1, 2, 3]"),
                .contains("Rust String Slice", "Use a range 0..5 to slice a string variable 's' in Rust.", "&s[0..5]"),
                .contains("Rust HashMap", "Create a HashMap in Rust.", "HashMap::new()"),
                .contains("Rust Derive", "Derive Debug and Clone for a struct in Rust. Order: Debug, Clone.", "#[derive(Debug, Clone)]"),
            ],
        )
    }

    static var programmingWeb: EvaluationManifest.Suite {
        EvaluationManifest.Suite(
            title: "JavaScript/TypeScript Capabilities",
            description: "Tests JS/TS code generation.",
            cases: [
                .contains("JS Console Log", "Log 'Hello' to the console in JavaScript.", "console.log(\"Hello\")"),
                .contains("JS Arrow Function", "Write an arrow function 'add' in JS that adds two numbers, 'a' and 'b'.", "const add = (a, b) =>"),
                .contains("TS User Interface", "Define a TypeScript interface 'User' with name (string).", "interface User", "name: string"),
                .contains("JS Car Class", "Define a class 'Car' with a constructor in JavaScript.", "class Car", "constructor("),
                .contains("JS Promise", "Create a Promise that resolves to 'Success' in JS.", "new Promise", "resolve('Success')"),
                .contains("JS Async Function", "Write an async function 'fetchData' in JS.", "async function fetchData"),
                .contains("JS Map", "Use map to double values in array 'arr' in JS. Use 'n' as the argument.", "arr.map"),
                .contains("JS Filter Even", "Filter even numbers from array 'arr' in JS. Use 'n' as the argument name and use strict equality.", "arr.filter", "n % 2 === 0"),
                .contains("JS Reduce Sum", "Use reduce to sum an array 'arr' in JS.", "arr.reduce"),
                .contains("JS Destructuring", "Destructure 'name' property from object 'user' in JS using const.", "const { name } = user"),
                .contains("JS Spread Arrays", "Use spread operator to combine two arrays 'arr1' and 'arr2' in JS inside a new array.", "[...arr1, ...arr2]"),
                .contains("JS Import React", "Import 'React' from 'react' in JS.", "import React from 'react'"),
                .contains("JS Select Item", "Select an element with id 'app' in JS.", "document.getElementById('app')"),
                .contains("JS Event Listener", "Add a click event listener to button 'btn' in JS.", "btn.addEventListener('click',"),
                .contains("JS Fetch API", "Use fetch API to get data from '/api' in JS.", "fetch('/api')"),
                .contains("JS JSON Parse", "Parse a JSON string 'str' in JS.", "JSON.parse(str)"),
                .contains("React Component App", "Create a functional React component named 'App'.", "function App()", "return"),
                .contains("React useState", "Use useState hook for a counter in React. Use 'count' and 'setCount' initialized to 0.", "const [count, setCount] = useState(0)"),
                .contains("TS Type Alias", "Define a type alias 'ID' as string or number in TS.", "type ID = string | number"),
                .contains("TS Generic Identity", "Create a generic function 'identity' in TS that takes 'arg' of type 'T'.", "function identity<T>(arg: T): T"),
            ],
        )
    }
}
